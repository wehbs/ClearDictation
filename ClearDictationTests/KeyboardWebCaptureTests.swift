import ClearDictationKit
import Foundation
import Testing
import UIKit
import WebKit

/// End-to-end `WKWebView` capture regression tests running on iOS Simulator.
/// Exercises the real HTML/JS capture engine, `WKScriptMessageHandler` generation filtering,
/// `AudioWorkletNode` + `ScriptProcessorNode` downsampling, `AudioWAVWriter`, and timeout cancellation.
@Suite("KeyboardWebCapture")
@MainActor
struct KeyboardWebCaptureTests {

    private func makeHostContainer() -> UIView {
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 154))
        if let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
            ?? UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows)
            .first {
            window.addSubview(container)
        }
        return container
    }

    private func waitUntil(
        timeout: Duration = .seconds(6),
        condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return condition()
    }

    /// Generates JS that replaces `getUserMedia` on both `MediaDevices.prototype` and
    /// `navigator.mediaDevices` and pins `navigator.mediaDevices` on `window`.
    ///
    /// WebKit's `MediaDevices` IDL lacks `GenerateIsReachable`, and `virtualHasPendingActivity()`
    /// is `false` when no `devicechange` listener is attached — so setting only an own property on
    /// `navigator.mediaDevices` lets JSC garbage-collect the `JSMediaDevices` wrapper mid-test and
    /// revert later `getUserMedia` calls to the real Simulator microphone (`CoreAudioCaptureUnit`).
    private func installMockGetUserMediaJS(body: String) -> String {
        """
        const __mockGetUserMedia = async function () {
        \(body)
        };
        if (typeof MediaDevices !== 'undefined' && MediaDevices.prototype) {
          try {
            Object.defineProperty(MediaDevices.prototype, 'getUserMedia', {
              value: __mockGetUserMedia,
              configurable: true,
              writable: true
            });
          } catch (_) {
            MediaDevices.prototype.getUserMedia = __mockGetUserMedia;
          }
        }
        if (!navigator.mediaDevices) {
          try {
            Object.defineProperty(navigator, 'mediaDevices', {
              value: { getUserMedia: __mockGetUserMedia },
              configurable: true
            });
          } catch (_) {}
        } else {
          navigator.mediaDevices.getUserMedia = __mockGetUserMedia;
        }
        window.__retainedMediaDevices = navigator.mediaDevices;
        """
    }

    /// Returns a document-start JS script that replaces `navigator.mediaDevices.getUserMedia`
    /// with a deterministic 440 Hz WebAudio sine stream (and optionally disables `AudioWorklet`
    /// before page prewarm so the `ScriptProcessorNode` fallback path is genuinely exercised).
    private func syntheticMicScript(disableAudioWorklet: Bool = false) -> String {
        let mockGUM = installMockGetUserMediaJS(body: """
            const Ctx = window.AudioContext || window.webkitAudioContext;
            const srcCtx = new Ctx();
            srcCtx.__isSyntheticMicCtx = true;
            if (srcCtx.state === 'suspended') {
              try { await srcCtx.resume(); } catch (_) {}
            }
            const osc = srcCtx.createOscillator();
            osc.type = 'sine';
            osc.frequency.value = 440;
            const gain = srcCtx.createGain();
            gain.gain.value = 0.25;
            const dest = srcCtx.createMediaStreamDestination();
            osc.connect(gain);
            gain.connect(dest);
            osc.start();
            const stream = dest.stream;
            stream.getTracks().forEach((t) => {
              const origStop = t.stop.bind(t);
              t.stop = function () {
                try { osc.stop(); } catch (_) {}
                try { srcCtx.close(); } catch (_) {}
                origStop();
              };
            });
            return stream;
        """)
        return """
        (function () {
          const disableWorklet = \(disableAudioWorklet ? "true" : "false");
          if (disableWorklet) {
            try { window.AudioWorkletNode = undefined; } catch (_) {}
            if (typeof AudioContext !== 'undefined') {
              try {
                Object.defineProperty(AudioContext.prototype, 'audioWorklet', {
                  get: function () { return undefined; },
                  configurable: true
                });
              } catch (_) {}
            }
          }
        \(mockGUM)
        })();
        """
    }

    private func checkMeterCadence(peakCount: Int, chunkSizes: [Int]) {
        // Check while live, before stop flushes a partial chunk. At most one
        // additional reading can have arrived from the next half-filled buffer.
        #expect(!chunkSizes.isEmpty)
        #expect(chunkSizes.allSatisfy { $0 == 1_600 * MemoryLayout<Int16>.size })
        let expected = chunkSizes.count * 2
        #expect(peakCount == expected || peakCount == expected + 1)
    }

    @Test("Start does not self-abort after startTimeoutTask cancels, produces audible 16 kHz WAV via AudioWorklet")
    func startLiveAndStopViaAudioWorklet() async throws {
        let host = makeHostContainer()
        defer { host.removeFromSuperview() }

        let capture = KeyboardWebCapture()
        capture.debugAtDocumentStartScript = syntheticMicScript(disableAudioWorklet: false)
        defer { capture.teardown() }

        capture.attach(to: host)
        var prewarmDone = false
        capture.prewarmIfPermitted(hasFullAccess: true) {
            prewarmDone = true
        }
        #expect(await waitUntil(timeout: .seconds(6)) { prewarmDone && capture.debugIsPageLoaded })

        var didGoLive = false
        var peakCount = 0
        var chunkSizes: [Int] = []
        var receivedError: String?

        try await capture.startCapture(
            onLive: { didGoLive = true },
            onLevel: { _ in peakCount += 1 },
            onError: { receivedError = $0 },
            onPCMChunk: { data, _ in chunkSizes.append(data.count) }
        )

        // Regression guard: `finishStart(.success)` cancels `startTimeoutTask`.
        // Previously missing `!Task.isCancelled` caused `abortStart(stopJS: true)` 2 ms later!
        let genAfterStart = capture.debugCaptureGeneration
        try? await Task.sleep(for: .milliseconds(450))
        #expect(receivedError == nil)
        #expect(capture.isBusy == true)
        #expect(capture.debugCaptureGeneration == genAfterStart)
        #expect(didGoLive == true)
        checkMeterCadence(peakCount: peakCount, chunkSizes: chunkSizes)

        let result = try #require(await capture.stopCapture())
        defer { try? FileManager.default.removeItem(at: result.wavURL) }

        #expect(capture.isBusy == false)
        #expect(result.frames > 1_600)
        #expect(result.durationSeconds >= 0.2)
        let energy = try AudioWAVWriter.analyzeEnergy(at: result.wavURL)
        #expect(energy.hasAudibleAudio == true)
    }

    @Test("Falls back seamlessly to ScriptProcessorNode when AudioWorklet is unavailable")
    func scriptProcessorFallbackCapturesAudibleAudio() async throws {
        let host = makeHostContainer()
        defer { host.removeFromSuperview() }

        let capture = KeyboardWebCapture()
        capture.debugAtDocumentStartScript = syntheticMicScript(disableAudioWorklet: true)
        defer { capture.teardown() }

        capture.attach(to: host)
        var loaded = false
        capture.prewarmIfPermitted(hasFullAccess: true) {
            loaded = true
        }
        #expect(await waitUntil(timeout: .seconds(6)) { loaded && capture.debugIsPageLoaded })

        let webView = try #require(capture.debugWebView)
        let workletUndefined = try await webView.evaluateJavaScript("typeof AudioWorkletNode === 'undefined'") as? Bool
        #expect(workletUndefined == true)

        var didGoLive = false
        var peakCount = 0
        var chunkSizes: [Int] = []
        var receivedError: String?
        try await capture.startCapture(
            onLive: { didGoLive = true },
            onLevel: { _ in peakCount += 1 },
            onError: { receivedError = $0 },
            onPCMChunk: { data, _ in chunkSizes.append(data.count) }
        )

        try? await Task.sleep(for: .milliseconds(450))
        #expect(receivedError == nil)
        #expect(didGoLive == true)
        checkMeterCadence(peakCount: peakCount, chunkSizes: chunkSizes)

        let result = try #require(await capture.stopCapture())
        defer { try? FileManager.default.removeItem(at: result.wavURL) }
        #expect(result.frames > 1_600)
        let energy = try AudioWAVWriter.analyzeEnergy(at: result.wavURL)
        #expect(energy.hasAudibleAudio == true)
    }

    @Test("Cancel immediately invalidates generation and leaves capture idle for next session")
    func cancelAndRestartSucceedsCleanly() async throws {
        let host = makeHostContainer()
        defer { host.removeFromSuperview() }

        let capture = KeyboardWebCapture()
        capture.debugAtDocumentStartScript = syntheticMicScript()
        defer { capture.teardown() }

        capture.attach(to: host)
        var loaded = false
        capture.prewarmIfPermitted(hasFullAccess: true) {
            loaded = true
        }
        #expect(await waitUntil(timeout: .seconds(6)) { loaded && capture.debugIsPageLoaded })

        try await capture.startCapture(
            onLive: {},
            onLevel: { _ in },
            onError: { _ in }
        )
        let firstGen = capture.debugCaptureGeneration
        capture.cancelCapture()
        #expect(capture.isBusy == false)
        #expect(capture.debugCaptureGeneration > firstGen)

        // Second session after cancel starts and finishes cleanly.
        var secondLive = false
        try await capture.startCapture(
            onLive: { secondLive = true },
            onLevel: { _ in },
            onError: { _ in }
        )
        try? await Task.sleep(for: .milliseconds(350))
        #expect(secondLive == true)
        let result = try #require(await capture.stopCapture())
        defer { try? FileManager.default.removeItem(at: result.wavURL) }
        #expect(result.frames > 800)
    }

    @Test("Stop returns immediately after flush without blocking on slow AudioContext.suspend, and follow-up start still works")
    func nonBlockingAudioContextSuspendOnStop() async throws {
        let host = makeHostContainer()
        defer { host.removeFromSuperview() }

        let slowSuspendPatch = """
        (function () {
          const Ctx = window.AudioContext || window.webkitAudioContext;
          if (Ctx && Ctx.prototype && Ctx.prototype.suspend) {
            const origSuspend = Ctx.prototype.suspend;
            Ctx.prototype.suspend = function () {
              return new Promise((resolve) => {
                setTimeout(() => {
                  Promise.resolve(origSuspend.call(this)).then(resolve, resolve);
                }, 600);
              });
            };
          }
        })();
        """

        let capture = KeyboardWebCapture()
        capture.debugAtDocumentStartScript = syntheticMicScript() + "\n" + slowSuspendPatch
        defer { capture.teardown() }

        capture.attach(to: host)
        var loaded = false
        capture.prewarmIfPermitted(hasFullAccess: true) {
            loaded = true
        }
        #expect(await waitUntil(timeout: .seconds(6)) { loaded && capture.debugIsPageLoaded })

        var didGoLive = false
        try await capture.startCapture(
            onLive: { didGoLive = true },
            onLevel: { _ in },
            onError: { _ in }
        )
        try? await Task.sleep(for: .milliseconds(350))
        #expect(didGoLive == true)

        let stopStart = ContinuousClock.now
        let result = try #require(await capture.stopCapture())
        let stopElapsed = stopStart.duration(to: .now)
        defer { try? FileManager.default.removeItem(at: result.wavURL) }

        #expect(result.frames > 800)
        // Must complete well before the 600 ms mocked AudioContext.suspend() resolves.
        #expect(stopElapsed < .milliseconds(400))

        // Rapid follow-up capture while previous suspend is still in flight must recover cleanly.
        var secondLive = false
        try await capture.startCapture(
            onLive: { secondLive = true },
            onLevel: { _ in },
            onError: { _ in }
        )
        try? await Task.sleep(for: .milliseconds(300))
        #expect(secondLive == true)
        let result2 = try #require(await capture.stopCapture())
        defer { try? FileManager.default.removeItem(at: result2.wavURL) }
        #expect(result2.frames > 800)
    }

    @Test("First-frame watchdog recovers automatically from a stalled AudioWorklet instead of recording 0 frames")
    func stalledWorkletSelfHealsAndCapturesAudio() async throws {
        let host = makeHostContainer()
        defer { host.removeFromSuperview() }

        // Replace AudioWorkletNode with a silent dummy that connects cleanly but NEVER emits 'live' or PCM.
        let stalledWorkletPatch = """
        (function () {
          window.AudioWorkletNode = function StalledWorkletNode(ctx) {
            const gain = ctx.createGain();
            gain.port = { onmessage: null, postMessage: function () {} };
            return gain;
          };
        })();
        """

        let capture = KeyboardWebCapture()
        capture.debugAtDocumentStartScript = syntheticMicScript() + "\n" + stalledWorkletPatch
        defer { capture.teardown() }

        capture.attach(to: host)
        var loaded = false
        capture.prewarmIfPermitted(hasFullAccess: true) {
            loaded = true
        }
        #expect(await waitUntil(timeout: .seconds(6)) { loaded && capture.debugIsPageLoaded })

        var didGoLive = false
        var receivedError: String?
        try await capture.startCapture(
            onLive: { didGoLive = true },
            onLevel: { _ in },
            onError: { receivedError = $0 }
        )

        // Must NOT falsely fire onLive before the 450 ms watchdog recovers onto ScriptProcessorNode.
        try? await Task.sleep(for: .milliseconds(250))
        #expect(didGoLive == false)

        // After the 450 ms watchdog fires, real audio must flow and trigger onLive cleanly.
        #expect(await waitUntil(timeout: .seconds(2)) { didGoLive })
        try? await Task.sleep(for: .milliseconds(350))
        #expect(receivedError == nil)

        let result = try #require(await capture.stopCapture())
        defer { try? FileManager.default.removeItem(at: result.wavURL) }
        #expect(result.frames > 1_600)
        #expect(result.durationSeconds >= 0.2)
        let energy = try AudioWAVWriter.analyzeEnergy(at: result.wavURL)
        #expect(energy.hasAudibleAudio == true)
    }

    @Test("Rapid cancel + restart does not allow a stale startCaptureAsync to kill the new live recording")
    func staleStartDoesNotKillNewLiveSession() async throws {
        let host = makeHostContainer()
        defer { host.removeFromSuperview() }

        // Delay the FIRST resume() by 220 ms so Session 1 resolves AFTER Session 2 is already live.
        let slowFirstResumePatch = """
        (function () {
          const AC = window.AudioContext || window.webkitAudioContext;
          if (!AC || !AC.prototype.resume) return;
          const origResume = AC.prototype.resume;
          let calls = 0;
          AC.prototype.resume = function () {
            calls += 1;
            const self = this;
            if (calls === 1) {
              return new Promise((resolve, reject) => {
                setTimeout(() => {
                  Promise.resolve(origResume.call(self)).then(resolve, reject);
                }, 220);
              });
            }
            return origResume.call(this);
          };
        })();
        """

        let capture = KeyboardWebCapture()
        capture.debugAtDocumentStartScript = syntheticMicScript() + "\n" + slowFirstResumePatch
        defer { capture.teardown() }

        capture.attach(to: host)
        var loaded = false
        capture.prewarmIfPermitted(hasFullAccess: true) {
            loaded = true
        }
        #expect(await waitUntil(timeout: .seconds(6)) { loaded && capture.debugIsPageLoaded })

        // Start Session 1 (suspends inside slow resume()), then rapidly cancel it after 40 ms.
        let session1Task = Task {
            try? await capture.startCapture(onLive: {}, onLevel: { _ in }, onError: { _ in })
        }
        try? await Task.sleep(for: .milliseconds(40))
        capture.cancelCapture()
        _ = await session1Task.value

        // Immediately start Session 2 — it must go live and stay alive past Session 1's 220 ms wakeup.
        var session2Live = false
        var session2Error: String?
        try await capture.startCapture(
            onLive: { session2Live = true },
            onLevel: { _ in },
            onError: { session2Error = $0 }
        )
        #expect(await waitUntil(timeout: .seconds(3)) { session2Live })
        // Wait well past Session 1's 220 ms stale resume wakeup to prove Session 2 stays capturing!
        try? await Task.sleep(for: .milliseconds(450))
        #expect(session2Error == nil)

        let result = try #require(await capture.stopCapture())
        defer { try? FileManager.default.removeItem(at: result.wavURL) }
        #expect(result.frames > 3_200)
        #expect(result.durationSeconds >= 0.25)
        let energy = try AudioWAVWriter.analyzeEnergy(at: result.wavURL)
        #expect(energy.hasAudibleAudio == true)
    }

    @Test("All-zero AudioWorklet stream self-heals via fresh getUserMedia and AudioContext before going live")
    func silentZeroAudioStreamSelfHealsAndCapturesAudibleAudio() async throws {
        let host = makeHostContainer()
        defer { host.removeFromSuperview() }

        // First getUserMedia call returns a live-ticking all-zero digital silence stream (simulating a
        // wedged iOS WebKit MediaStreamAudioSourceNode / muted track); second call returns 440 Hz audio.
        let silentThenAudibleScript = """
        (function () {
          window.__gumCalls = 0;
          window.__liveSeenBeforeRecovery = false;
          const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.capture;
          if (handler && handler.postMessage) {
            window.__retainedCaptureHandler = handler;
            const origPost = handler.postMessage.bind(handler);
            handler.postMessage = function (msg) {
              if (msg && msg.type === 'live' && window.__gumCalls < 2) {
                window.__liveSeenBeforeRecovery = true;
              }
              return origPost(msg);
            };
          }
        \(installMockGetUserMediaJS(body: """
            window.__gumCalls += 1;
            const callIndex = window.__gumCalls;
            const Ctx = window.AudioContext || window.webkitAudioContext;
            const srcCtx = new Ctx();
            srcCtx.__isSyntheticMicCtx = true;
            if (srcCtx.state === 'suspended') {
              try { await srcCtx.resume(); } catch (_) {}
            }
            const amplitude = callIndex === 1 ? 0.0 : 0.25;
            const sr = srcCtx.sampleRate || 48000;
            const buffer = srcCtx.createBuffer(1, Math.max(1024, Math.round(sr)), sr);
            if (amplitude > 0) {
              const data = buffer.getChannelData(0);
              for (let i = 0; i < data.length; i++) {
                data[i] = amplitude * Math.sin(2 * Math.PI * 440 * i / sr);
              }
            }
            const source = srcCtx.createBufferSource();
            source.buffer = buffer;
            source.loop = true;
            const dest = srcCtx.createMediaStreamDestination();
            source.connect(dest);
            source.start();
            const stream = dest.stream;
            stream.getTracks().forEach((t) => {
              const origStop = t.stop.bind(t);
              t.stop = function () {
                try { source.stop(); } catch (_) {}
                try { srcCtx.close(); } catch (_) {}
                origStop();
              };
            });
            return stream;
        """))
        })();
        """

        let capture = KeyboardWebCapture()
        capture.debugAtDocumentStartScript = silentThenAudibleScript
        defer { capture.teardown() }

        capture.attach(to: host)
        var loaded = false
        capture.prewarmIfPermitted(hasFullAccess: true) { loaded = true }
        #expect(await waitUntil(timeout: .seconds(6)) { loaded && capture.debugIsPageLoaded })

        var didGoLive = false
        var chunkCount = 0
        var receivedError: String?
        try await capture.startCapture(
            onLive: { didGoLive = true },
            onLevel: { _ in },
            onError: { receivedError = $0 },
            onPCMChunk: { _, _ in chunkCount += 1 }
        )

        // After the 450 ms watchdog re-acquires getUserMedia and rebuilds AudioContext, real audio flows.
        #expect(await waitUntil(timeout: .seconds(3)) { didGoLive && chunkCount >= 2 })
        #expect(receivedError == nil)

        let webView = try #require(capture.debugWebView)
        let liveBeforeRecovery = try await webView.evaluateJavaScript("window.__liveSeenBeforeRecovery") as? Bool
        let gumCalls = try await webView.evaluateJavaScript("window.__gumCalls") as? Int
        #expect(liveBeforeRecovery == false)
        #expect(gumCalls == 2)

        let result = try #require(await capture.stopCapture())
        defer { try? FileManager.default.removeItem(at: result.wavURL) }
        #expect(result.frames > 1_600)
        #expect(result.maxPeak > 0.1)
        let energy = try AudioWAVWriter.analyzeEnergy(at: result.wavURL)
        #expect(energy.hasAudibleAudio == true)
    }

    @Test("Persistent zero-audio captures still go live after recovery and escalate to WebView respawn on strike 2")
    func persistentZeroAudioEscalatesToWebViewRespawn() async throws {
        let host = makeHostContainer()
        defer { host.removeFromSuperview() }

        let alwaysZeroScript = """
        (function () {
          window.__gumCalls = 0;
        \(installMockGetUserMediaJS(body: """
            window.__gumCalls += 1;
            const Ctx = window.AudioContext || window.webkitAudioContext;
            const srcCtx = new Ctx();
            srcCtx.__isSyntheticMicCtx = true;
            if (srcCtx.state === 'suspended') {
              try { await srcCtx.resume(); } catch (_) {}
            }
            const sr = srcCtx.sampleRate || 48000;
            const buffer = srcCtx.createBuffer(1, Math.max(1024, Math.round(sr)), sr);
            const source = srcCtx.createBufferSource();
            source.buffer = buffer;
            source.loop = true;
            const dest = srcCtx.createMediaStreamDestination();
            source.connect(dest);
            source.start();
            const stream = dest.stream;
            stream.getTracks().forEach((t) => {
              const origStop = t.stop.bind(t);
              t.stop = function () {
                try { source.stop(); } catch (_) {}
                try { srcCtx.close(); } catch (_) {}
                origStop();
              };
            });
            return stream;
        """))
        })();
        """

        let capture = KeyboardWebCapture()
        capture.debugAtDocumentStartScript = alwaysZeroScript
        defer { capture.teardown() }

        capture.attach(to: host)
        var loaded = false
        capture.prewarmIfPermitted(hasFullAccess: true) { loaded = true }
        #expect(await waitUntil(timeout: .seconds(6)) { loaded && capture.debugIsPageLoaded })
        let initialWebView = try #require(capture.debugWebView)

        // Strike 1: goes live via recovered allowSilentLive processor, ends with maxPeak == 0,
        // resets AudioContext without respawning WKWebView yet.
        var live1 = false
        try await capture.startCapture(onLive: { live1 = true }, onLevel: { _ in }, onError: { _ in })
        #expect(await waitUntil(timeout: .seconds(3)) { live1 })
        try? await Task.sleep(for: .milliseconds(250))
        let result1 = try #require(await capture.stopCapture())
        defer { try? FileManager.default.removeItem(at: result1.wavURL) }
        #expect(result1.frames > 0)
        #expect(result1.maxPeak == 0)
        #expect(capture.debugWebView === initialWebView)

        // Exercise JSC GC pressure between strikes to ensure the mocked getUserMedia stays
        // intact even if WebKit sweeps unreferenced DOM wrappers.
        _ = try await initialWebView.evaluateJavaScript("""
        (function () {
          for (let i = 0; i < 64; i++) {
            const arr = new Array(200000);
            arr[0] = i;
          }
          return true;
        })()
        """)

        // Strike 2: second consecutive all-zero capture escalates and respawns a fresh WKWebView.
        var live2 = false
        try await capture.startCapture(onLive: { live2 = true }, onLevel: { _ in }, onError: { _ in })
        #expect(await waitUntil(timeout: .seconds(3)) { live2 })
        try? await Task.sleep(for: .milliseconds(250))
        let gumCalls = try await initialWebView.evaluateJavaScript("window.__gumCalls") as? Int
        #expect(gumCalls == 4)
        let result2 = try #require(await capture.stopCapture())
        defer { try? FileManager.default.removeItem(at: result2.wavURL) }
        #expect(result2.frames > 0)
        #expect(result2.maxPeak == 0)
        #expect(capture.debugWebView !== initialWebView)
    }

    @Test("Idle AudioContext reset keeps WKWebView loaded and captures cleanly on next start")
    func resetAudioContextIfIdleAllowsCleanRestart() async throws {
        let host = makeHostContainer()
        defer { host.removeFromSuperview() }

        let capture = KeyboardWebCapture()
        capture.debugAtDocumentStartScript = syntheticMicScript()
        defer { capture.teardown() }

        capture.attach(to: host)
        var loaded = false
        capture.prewarmIfPermitted(hasFullAccess: true) { loaded = true }
        #expect(await waitUntil(timeout: .seconds(6)) { loaded && capture.debugIsPageLoaded })
        let originalWebView = try #require(capture.debugWebView)

        var live1 = false
        try await capture.startCapture(onLive: { live1 = true }, onLevel: { _ in }, onError: { _ in })
        #expect(await waitUntil(timeout: .seconds(3)) { live1 })
        try? await Task.sleep(for: .milliseconds(250))
        let result1 = try #require(await capture.stopCapture())
        defer { try? FileManager.default.removeItem(at: result1.wavURL) }
        #expect(result1.maxPeak > 0.1)

        // Simulate keyboard dismissal resetting the AudioContext while keeping the page loaded.
        capture.resetAudioContextIfIdle()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(capture.debugIsPageLoaded == true)
        #expect(capture.debugWebView === originalWebView)

        var live2 = false
        try await capture.startCapture(onLive: { live2 = true }, onLevel: { _ in }, onError: { _ in })
        #expect(await waitUntil(timeout: .seconds(3)) { live2 })
        try? await Task.sleep(for: .milliseconds(300))
        let result2 = try #require(await capture.stopCapture())
        defer { try? FileManager.default.removeItem(at: result2.wavURL) }
        #expect(result2.maxPeak > 0.1)
        let energy = try AudioWAVWriter.analyzeEnergy(at: result2.wavURL)
        #expect(energy.hasAudibleAudio == true)
    }

    @Test("visibilitychange during stop drain does not truncate trailing flush and defers AudioContext close")
    func visibilityChangeDuringDrainPreservesTrailingAudioAndDefersClose() async throws {
        let host = makeHostContainer()
        defer { host.removeFromSuperview() }

        let drainVisibilityPatch = """
        (function () {
          window.__ctxCloseCount = 0;
          window.__hiddenState = false;
          window.__resetResultDuringDrain = null;
          window.__closeCountBeforeStopped = -1;

          Object.defineProperty(document, 'hidden', {
            get: function () { return window.__hiddenState; },
            configurable: true
          });

          const AC = window.AudioContext || window.webkitAudioContext;
          if (AC && AC.prototype && AC.prototype.close) {
            const origClose = AC.prototype.close;
            AC.prototype.close = function () {
              if (!this.__isSyntheticMicCtx) {
                window.__ctxCloseCount += 1;
              }
              return origClose.call(this);
            };
          }

          const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.capture;
          if (handler && handler.postMessage) {
            window.__retainedCaptureHandler = handler;
            const origPost = handler.postMessage.bind(handler);
            handler.postMessage = function (msg) {
              if (msg && msg.type === 'stopped') {
                window.__closeCountBeforeStopped = window.__ctxCloseCount;
              }
              return origPost(msg);
            };
          }

          // Trigger hidden visibilitychange deterministically inside stopCaptureAsync's 20 ms drain.
          const origSetTimeout = window.setTimeout;
          window.setTimeout = function (fn, delay) {
            if (delay === 20 && typeof window.clearDictationResetAudioContext === 'function') {
              return origSetTimeout.call(window, function () {
                window.__hiddenState = true;
                window.__resetResultDuringDrain = window.clearDictationResetAudioContext();
                document.dispatchEvent(new Event('visibilitychange'));
                fn();
              }, delay);
            }
            return origSetTimeout.apply(window, arguments);
          };
        })();
        """

        let capture = KeyboardWebCapture()
        capture.debugAtDocumentStartScript = syntheticMicScript(disableAudioWorklet: false) + "\n" + drainVisibilityPatch
        defer { capture.teardown() }

        capture.attach(to: host)
        var loaded = false
        capture.prewarmIfPermitted(hasFullAccess: true) { loaded = true }
        #expect(await waitUntil(timeout: .seconds(6)) { loaded && capture.debugIsPageLoaded })

        var chunkCount = 0
        var framesBeforeStop = 0
        try await capture.startCapture(
            onLive: {},
            onLevel: { _ in },
            onError: { _ in },
            onPCMChunk: { data, _ in
                chunkCount += 1
                framesBeforeStop += data.count / MemoryLayout<Int16>.size
            }
        )
        #expect(await waitUntil(timeout: .seconds(3)) { chunkCount >= 2 })
        let snapshotFramesBeforeStop = framesBeforeStop

        let result = try #require(await capture.stopCapture())
        defer { try? FileManager.default.removeItem(at: result.wavURL) }

        let webView = try #require(capture.debugWebView)
        let resetDuringDrain = try await webView.evaluateJavaScript("window.__resetResultDuringDrain") as? Bool
        let closeBeforeStopped = try await webView.evaluateJavaScript("window.__closeCountBeforeStopped") as? Int
        let closeAfterStopped = try await webView.evaluateJavaScript("window.__ctxCloseCount") as? Int

        #expect(resetDuringDrain == false)
        #expect(closeBeforeStopped == 0)
        #expect(closeAfterStopped == 1)
        // Drain + worklet flush must deliver trailing frames beyond what arrived prior to stop.
        #expect(Int(result.frames) > snapshotFramesBeforeStop)
        let energy = try AudioWAVWriter.analyzeEnergy(at: result.wavURL)
        #expect(energy.hasAudibleAudio == true)
    }

    private func countLeadingZeroPCM16Frames(at wavURL: URL) throws -> Int {
        let data = try Data(contentsOf: wavURL)
        guard data.count >= 44 else { return 0 }
        // Locate the RIFF 'data' subchunk payload.
        var offset = 12
        var pcmRange: Range<Int>?
        while offset + 8 <= data.count {
            let id = String(data: data[offset..<(offset + 4)], encoding: .ascii)
            let size = Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self).littleEndian })
            let bodyStart = offset + 8
            let bodyEnd = min(data.count, bodyStart + size)
            if id == "data" {
                pcmRange = bodyStart..<bodyEnd
                break
            }
            offset = bodyStart + size + (size % 2)
        }
        guard let pcmRange else { return 0 }
        var leadingZeros = 0
        data.withUnsafeBytes { raw in
            var pos = pcmRange.lowerBound
            while pos + 2 <= pcmRange.upperBound {
                let sample = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: pos, as: Int16.self))
                if sample != 0 { break }
                leadingZeros += 1
                pos += 2
            }
        }
        return leadingZeros
    }

    @Test("Noise-gated silence followed by finite 130 ms speech preserves leading pre-roll so short dictations pass the 200 ms gate",
          arguments: [false, true])
    func noiseGatedShortDictationPreservesPreRoll(disableAudioWorklet: Bool) async throws {
        let host = makeHostContainer()
        defer { host.removeFromSuperview() }

        // Emits 200 ms of pure 0.0 digital silence followed by a finite 130 ms 440 Hz tone burst,
        // scheduled when createMediaStreamSource attaches so slow AudioContext/addModule warmup on
        // loaded CI cannot consume the silence window or race the 450 ms watchdog.
        let gatedMicScript = """
        (function () {
          const disableWorklet = \(disableAudioWorklet ? "true" : "false");
          window.__gumCalls = 0;
          window.__burstDone = false;
          window.__scheduleBurst = null;
          if (disableWorklet) {
            try { window.AudioWorkletNode = undefined; } catch (_) {}
            if (typeof AudioContext !== 'undefined') {
              try {
                Object.defineProperty(AudioContext.prototype, 'audioWorklet', {
                  get: function () { return undefined; },
                  configurable: true
                });
              } catch (_) {}
            }
          }
          const AC = window.AudioContext || window.webkitAudioContext;
          if (AC && AC.prototype && AC.prototype.createMediaStreamSource) {
            const origCreateSource = AC.prototype.createMediaStreamSource;
            AC.prototype.createMediaStreamSource = function (stream) {
              const node = origCreateSource.call(this, stream);
              if (typeof window.__scheduleBurst === 'function') {
                const fn = window.__scheduleBurst;
                window.__scheduleBurst = null;
                fn();
              }
              return node;
            };
          }
        \(installMockGetUserMediaJS(body: """
            window.__gumCalls += 1;
            const Ctx = window.AudioContext || window.webkitAudioContext;
            const srcCtx = new Ctx();
            srcCtx.__isSyntheticMicCtx = true;
            if (srcCtx.state === 'suspended') {
              try { await srcCtx.resume(); } catch (_) {}
            }
            const osc = srcCtx.createOscillator();
            osc.type = 'sine';
            osc.frequency.value = 440;
            const gain = srcCtx.createGain();
            gain.gain.setValueAtTime(0.0, srcCtx.currentTime);
            const dest = srcCtx.createMediaStreamDestination();
            osc.connect(gain);
            gain.connect(dest);
            osc.onended = function () { window.__burstDone = true; };
            osc.start();
            window.__scheduleBurst = function () {
              const t = srcCtx.currentTime;
              gain.gain.setValueAtTime(0.0, t);
              gain.gain.setValueAtTime(0.25, t + 0.20);
              osc.stop(t + 0.20 + 0.13);
            };
            const stream = dest.stream;
            stream.getTracks().forEach((t) => {
              const origStop = t.stop.bind(t);
              t.stop = function () {
                try { osc.stop(); } catch (_) {}
                try { srcCtx.close(); } catch (_) {}
                origStop();
              };
            });
            return stream;
        """))
        })();
        """

        let capture = KeyboardWebCapture()
        capture.debugAtDocumentStartScript = gatedMicScript
        defer { capture.teardown() }

        capture.attach(to: host)
        var loaded = false
        capture.prewarmIfPermitted(hasFullAccess: true) { loaded = true }
        #expect(await waitUntil(timeout: .seconds(6)) { loaded && capture.debugIsPageLoaded })

        var didGoLive = false
        var firstPeak: Float?
        try await capture.startCapture(
            onLive: { didGoLive = true },
            onLevel: { if firstPeak == nil { firstPeak = $0 } },
            onError: { _ in }
        )

        let webView = try #require(capture.debugWebView)
        #expect(await waitUntil(timeout: .seconds(3)) { didGoLive })
        var burstDone = false
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if let done = try? await webView.evaluateJavaScript("window.__burstDone") as? Bool, done {
                burstDone = true
                break
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
        #expect(burstDone == true)
        try? await Task.sleep(for: .milliseconds(45))

        let result = try #require(await capture.stopCapture())
        defer { try? FileManager.default.removeItem(at: result.wavURL) }

        let gumCalls = try await webView.evaluateJavaScript("window.__gumCalls") as? Int
        #expect(gumCalls == 1)
        let leadingZeros = try countLeadingZeroPCM16Frames(at: result.wavURL)
        #expect(leadingZeros >= 2_200)
        #expect(try #require(firstPeak) > 0)
        #expect(result.durationSeconds >= 0.28)
        #expect(result.maxPeak > 0.1)
        let energy = try AudioWAVWriter.analyzeEnergy(at: result.wavURL)
        #expect(energy.hasAudibleAudio == true)
    }

    @Test("Short speech immediately after 450 ms watchdog recovery preserves carried pre-roll above the 200 ms gate",
          arguments: [false, true])
    func noiseGatedShortDictationPreservesPreRollAcrossWatchdogRecovery(disableAudioWorklet: Bool) async throws {
        let host = makeHostContainer()
        defer { host.removeFromSuperview() }

        // First stream delivers pure 0.0 gated silence until the 450 ms watchdog triggers recovery;
        // recovery stream delivers only a finite 130 ms burst of audible 440 Hz tone once attached.
        let crossRecoveryGatedScript = """
        (function () {
          const disableWorklet = \(disableAudioWorklet ? "true" : "false");
          window.__gumCalls = 0;
          window.__burstDone = false;
          window.__scheduleRecoveryBurst = null;
          if (disableWorklet) {
            try { window.AudioWorkletNode = undefined; } catch (_) {}
            if (typeof AudioContext !== 'undefined') {
              try {
                Object.defineProperty(AudioContext.prototype, 'audioWorklet', {
                  get: function () { return undefined; },
                  configurable: true
                });
              } catch (_) {}
            }
          }
          const AC = window.AudioContext || window.webkitAudioContext;
          if (AC && AC.prototype && AC.prototype.createMediaStreamSource) {
            const origCreateSource = AC.prototype.createMediaStreamSource;
            AC.prototype.createMediaStreamSource = function (stream) {
              const node = origCreateSource.call(this, stream);
              if (typeof window.__scheduleRecoveryBurst === 'function') {
                const fn = window.__scheduleRecoveryBurst;
                window.__scheduleRecoveryBurst = null;
                fn();
              }
              return node;
            };
          }
        \(installMockGetUserMediaJS(body: """
            window.__gumCalls += 1;
            const callIndex = window.__gumCalls;
            const Ctx = window.AudioContext || window.webkitAudioContext;
            const srcCtx = new Ctx();
            srcCtx.__isSyntheticMicCtx = true;
            if (srcCtx.state === 'suspended') {
              try { await srcCtx.resume(); } catch (_) {}
            }
            const osc = srcCtx.createOscillator();
            osc.type = 'sine';
            osc.frequency.value = 440;
            const gain = srcCtx.createGain();
            gain.gain.setValueAtTime(0.0, srcCtx.currentTime);
            const dest = srcCtx.createMediaStreamDestination();
            osc.connect(gain);
            gain.connect(dest);
            osc.start();
            if (callIndex === 2) {
              osc.onended = function () { window.__burstDone = true; };
              window.__scheduleRecoveryBurst = function () {
                const t = srcCtx.currentTime;
                gain.gain.setValueAtTime(0.25, t);
                osc.stop(t + 0.13);
              };
            }
            const stream = dest.stream;
            stream.getTracks().forEach((t) => {
              const origStop = t.stop.bind(t);
              t.stop = function () {
                try { osc.stop(); } catch (_) {}
                try { srcCtx.close(); } catch (_) {}
                origStop();
              };
            });
            return stream;
        """))
        })();
        """

        let capture = KeyboardWebCapture()
        capture.debugAtDocumentStartScript = crossRecoveryGatedScript
        defer { capture.teardown() }

        capture.attach(to: host)
        var loaded = false
        capture.prewarmIfPermitted(hasFullAccess: true) { loaded = true }
        #expect(await waitUntil(timeout: .seconds(6)) { loaded && capture.debugIsPageLoaded })

        var didGoLive = false
        try await capture.startCapture(
            onLive: { didGoLive = true },
            onLevel: { _ in },
            onError: { _ in }
        )

        let webView = try #require(capture.debugWebView)
        #expect(await waitUntil(timeout: .seconds(3)) { didGoLive })
        var burstDone = false
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if let done = try? await webView.evaluateJavaScript("window.__burstDone") as? Bool, done {
                burstDone = true
                break
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
        #expect(burstDone == true)
        try? await Task.sleep(for: .milliseconds(55))

        let result = try #require(await capture.stopCapture())
        defer { try? FileManager.default.removeItem(at: result.wavURL) }

        let gumCalls = try await webView.evaluateJavaScript("window.__gumCalls") as? Int
        #expect(gumCalls == 2)
        let leadingZeros = try countLeadingZeroPCM16Frames(at: result.wavURL)
        #expect(leadingZeros >= 4_000)
        #expect(result.durationSeconds >= 0.45)
        #expect(result.maxPeak > 0.1)
        let energy = try AudioWAVWriter.analyzeEnergy(at: result.wavURL)
        #expect(energy.hasAudibleAudio == true)
    }

    @Test("Sub-quantization Float32 signal that rounds to zero PCM16 still triggers recovery instead of falsely going live")
    func subQuantizationNoiseDoesNotSuppressRecovery() async throws {
        let host = makeHostContainer()
        defer { host.removeFromSuperview() }

        // 5e-6 is above 1e-6 float threshold but rounds to Int16 0 (5e-6 * 32767 = 0.16 < 0.5).
        let subLsbThenAudibleScript = """
        (function () {
          window.__gumCalls = 0;
          window.__liveSeenBeforeRecovery = false;
          const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.capture;
          if (handler && handler.postMessage) {
            window.__retainedCaptureHandler = handler;
            const origPost = handler.postMessage.bind(handler);
            handler.postMessage = function (msg) {
              if (msg && msg.type === 'live' && window.__gumCalls < 2) {
                window.__liveSeenBeforeRecovery = true;
              }
              return origPost(msg);
            };
          }
        \(installMockGetUserMediaJS(body: """
            window.__gumCalls += 1;
            const callIndex = window.__gumCalls;
            const Ctx = window.AudioContext || window.webkitAudioContext;
            const srcCtx = new Ctx();
            srcCtx.__isSyntheticMicCtx = true;
            if (srcCtx.state === 'suspended') {
              try { await srcCtx.resume(); } catch (_) {}
            }
            const amplitude = callIndex === 1 ? 5e-6 : 0.25;
            const sr = srcCtx.sampleRate || 48000;
            const buffer = srcCtx.createBuffer(1, Math.max(1024, Math.round(sr)), sr);
            const data = buffer.getChannelData(0);
            for (let i = 0; i < data.length; i++) {
              data[i] = amplitude * Math.sin(2 * Math.PI * 440 * i / sr);
            }
            const source = srcCtx.createBufferSource();
            source.buffer = buffer;
            source.loop = true;
            const dest = srcCtx.createMediaStreamDestination();
            source.connect(dest);
            source.start();
            const stream = dest.stream;
            stream.getTracks().forEach((t) => {
              const origStop = t.stop.bind(t);
              t.stop = function () {
                try { source.stop(); } catch (_) {}
                try { srcCtx.close(); } catch (_) {}
                origStop();
              };
            });
            return stream;
        """))
        })();
        """

        let capture = KeyboardWebCapture()
        capture.debugAtDocumentStartScript = subLsbThenAudibleScript
        defer { capture.teardown() }

        capture.attach(to: host)
        var loaded = false
        capture.prewarmIfPermitted(hasFullAccess: true) { loaded = true }
        #expect(await waitUntil(timeout: .seconds(6)) { loaded && capture.debugIsPageLoaded })

        var didGoLive = false
        var chunkCount = 0
        try await capture.startCapture(
            onLive: { didGoLive = true },
            onLevel: { _ in },
            onError: { _ in },
            onPCMChunk: { _, _ in chunkCount += 1 }
        )

        #expect(await waitUntil(timeout: .seconds(3)) { didGoLive && chunkCount >= 2 })

        let webView = try #require(capture.debugWebView)
        let liveBeforeRecovery = try await webView.evaluateJavaScript("window.__liveSeenBeforeRecovery") as? Bool
        let gumCalls = try await webView.evaluateJavaScript("window.__gumCalls") as? Int
        #expect(liveBeforeRecovery == false)
        #expect(gumCalls == 2)

        let result = try #require(await capture.stopCapture())
        defer { try? FileManager.default.removeItem(at: result.wavURL) }
        #expect(result.maxPeak > 0.1)
        let energy = try AudioWAVWriter.analyzeEnergy(at: result.wavURL)
        #expect(energy.hasAudibleAudio == true)
    }

    @Test("Muted recovery track suppresses live and PCM until onunmute fires")
    func mutedRecoveryTrackWaitsForUnmuteBeforeGoingLive() async throws {
        let host = makeHostContainer()
        defer { host.removeFromSuperview() }

        let mutedRecoveryScript = """
        (function () {
          window.__gumCalls = 0;
          window.__recoveryTrackMuted = true;
          window.__recoveryTrack = null;
          window.__unmuteRecoveryTrack = function () {
            window.__recoveryTrackMuted = false;
            if (window.__recoveryTrack && typeof window.__recoveryTrack.onunmute === 'function') {
              window.__recoveryTrack.onunmute();
            }
            return true;
          };
        \(installMockGetUserMediaJS(body: """
            window.__gumCalls += 1;
            const callIndex = window.__gumCalls;
            const Ctx = window.AudioContext || window.webkitAudioContext;
            const srcCtx = new Ctx();
            srcCtx.__isSyntheticMicCtx = true;
            if (srcCtx.state === 'suspended') {
              try { await srcCtx.resume(); } catch (_) {}
            }
            const sr = srcCtx.sampleRate || 48000;
            const buffer = srcCtx.createBuffer(1, Math.max(1024, Math.round(sr)), sr);
            const source = srcCtx.createBufferSource();
            source.buffer = buffer;
            source.loop = true;
            const dest = srcCtx.createMediaStreamDestination();
            source.connect(dest);
            source.start();
            const stream = dest.stream;
            const track = stream.getAudioTracks()[0];
            if (callIndex === 2 && track) {
              window.__recoveryTrack = track;
              Object.defineProperty(track, 'muted', {
                get: function () { return window.__recoveryTrackMuted; },
                configurable: true
              });
            }
            stream.getTracks().forEach((t) => {
              const origStop = t.stop.bind(t);
              t.stop = function () {
                try { source.stop(); } catch (_) {}
                try { srcCtx.close(); } catch (_) {}
                origStop();
              };
            });
            return stream;
        """))
        })();
        """

        let capture = KeyboardWebCapture()
        capture.debugAtDocumentStartScript = mutedRecoveryScript
        defer { capture.teardown() }

        capture.attach(to: host)
        var loaded = false
        capture.prewarmIfPermitted(hasFullAccess: true) { loaded = true }
        #expect(await waitUntil(timeout: .seconds(6)) { loaded && capture.debugIsPageLoaded })

        var didGoLive = false
        var chunkCount = 0
        var receivedError: String?
        try await capture.startCapture(
            onLive: { didGoLive = true },
            onLevel: { _ in },
            onError: { receivedError = $0 },
            onPCMChunk: { _, _ in chunkCount += 1 }
        )

        let webView = try #require(capture.debugWebView)
        // Wait until recovery stream #2 has been acquired with muted == true.
        var recoveryAcquired = false
        let deadline = ContinuousClock.now + .seconds(2.5)
        while ContinuousClock.now < deadline {
            if let calls = try? await webView.evaluateJavaScript("window.__gumCalls") as? Int, calls >= 2 {
                recoveryAcquired = true
                break
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        #expect(recoveryAcquired == true)

        // Allow several audio blocks to process while still muted — neither live nor PCM may fire.
        try? await Task.sleep(for: .milliseconds(250))
        #expect(didGoLive == false)
        #expect(chunkCount == 0)
        #expect(receivedError == nil)

        // Now unmute the recovery track — capture should transition live cleanly.
        _ = try await webView.evaluateJavaScript("window.__unmuteRecoveryTrack()")
        #expect(await waitUntil(timeout: .seconds(2)) { didGoLive && chunkCount >= 1 })
        #expect(receivedError == nil)

        let result = try #require(await capture.stopCapture())
        defer { try? FileManager.default.removeItem(at: result.wavURL) }
        #expect(result.frames > 0)
    }

    @Test("Recovery sample-rate change (16 kHz -> 8 kHz) replaces WAV writer cleanly with valid 8 kHz header")
    func rateChangeDuringRecoveryWritesValidReplacementWAV() async throws {
        let host = makeHostContainer()
        defer { host.removeFromSuperview() }

        let rateDropScript = """
        (function () {
          window.__gumCalls = 0;
          window.__ctxCreated = 0;
          const OrigAC = window.AudioContext || window.webkitAudioContext;
          function WrappedAC() {
            const ctx = new OrigAC();
            window.__ctxCreated += 1;
            // Capture's second AudioContext (after recovery closes the first) reports 8 kHz.
            if (window.__gumCalls >= 2) {
              Object.defineProperty(ctx, 'sampleRate', {
                get: function () { return 8000; },
                configurable: true
              });
            }
            return ctx;
          }
          WrappedAC.prototype = OrigAC.prototype;
          window.AudioContext = WrappedAC;
          window.webkitAudioContext = WrappedAC;

        \(installMockGetUserMediaJS(body: """
            window.__gumCalls += 1;
            const callIndex = window.__gumCalls;
            const srcCtx = new OrigAC();
            if (srcCtx.state === 'suspended') {
              try { await srcCtx.resume(); } catch (_) {}
            }
            const amplitude = callIndex === 1 ? 0.0 : 0.25;
            const sr = srcCtx.sampleRate || 48000;
            const buffer = srcCtx.createBuffer(1, Math.max(1024, Math.round(sr)), sr);
            if (amplitude > 0) {
              const data = buffer.getChannelData(0);
              for (let i = 0; i < data.length; i++) {
                data[i] = amplitude * Math.sin(2 * Math.PI * 440 * i / sr);
              }
            }
            const source = srcCtx.createBufferSource();
            source.buffer = buffer;
            source.loop = true;
            const dest = srcCtx.createMediaStreamDestination();
            source.connect(dest);
            source.start();
            const stream = dest.stream;
            stream.getTracks().forEach((t) => {
              const origStop = t.stop.bind(t);
              t.stop = function () {
                try { source.stop(); } catch (_) {}
                try { srcCtx.close(); } catch (_) {}
                origStop();
              };
            });
            return stream;
        """))
        })();
        """

        let capture = KeyboardWebCapture()
        capture.debugAtDocumentStartScript = rateDropScript
        defer { capture.teardown() }

        capture.attach(to: host)
        var loaded = false
        capture.prewarmIfPermitted(hasFullAccess: true) { loaded = true }
        #expect(await waitUntil(timeout: .seconds(6)) { loaded && capture.debugIsPageLoaded })

        var didGoLive = false
        var observedChunkRates: [Double] = []
        var maxLevel: Float = 0
        var receivedError: String?
        try await capture.startCapture(
            onLive: { didGoLive = true },
            onLevel: { level in maxLevel = max(maxLevel, level) },
            onError: { receivedError = $0 },
            onPCMChunk: { _, rate in observedChunkRates.append(rate) }
        )

        #expect(await waitUntil(timeout: .seconds(3)) { didGoLive && observedChunkRates.count >= 2 && maxLevel > 0.05 })
        #expect(receivedError == nil)
        #expect(observedChunkRates.allSatisfy { abs($0 - 8_000) < 1.0 })

        let result = try #require(await capture.stopCapture())
        defer { try? FileManager.default.removeItem(at: result.wavURL) }
        #expect(FileManager.default.fileExists(atPath: result.wavURL.path))
        #expect(result.frames > 0)

        let wavData = try Data(contentsOf: result.wavURL)
        #expect(wavData.count > 44)
        let headerRate = wavData.withUnsafeBytes { raw -> UInt32 in
            raw.loadUnaligned(fromByteOffset: 24, as: UInt32.self).littleEndian
        }
        #expect(headerRate == 8_000)
        let energy = try AudioWAVWriter.analyzeEnergy(at: result.wavURL)
        #expect(energy.hasAudibleAudio == true)
    }

    @Test("Stalled AudioWorklet.addModule does not wedge subsequent captures after cancel and idle reset")
    func stalledAddModuleDoesNotBlockSubsequentCaptureAfterReset() async throws {
        let host = makeHostContainer()
        defer { host.removeFromSuperview() }

        let stalledAddModulePatch = """
        (function () {
          window.__addModuleCalls = 0;
          window.__releaseStalledAddModule = null;
          if (typeof AudioWorklet !== 'undefined' && AudioWorklet.prototype && AudioWorklet.prototype.addModule) {
            const origAddModule = AudioWorklet.prototype.addModule;
            AudioWorklet.prototype.addModule = function (url) {
              window.__addModuleCalls += 1;
              if (window.__addModuleCalls === 1) {
                return new Promise((resolve) => {
                  window.__releaseStalledAddModule = resolve;
                });
              }
              return origAddModule.call(this, url);
            };
          }
        })();
        """

        let capture = KeyboardWebCapture()
        capture.debugAtDocumentStartScript = syntheticMicScript(disableAudioWorklet: false) + "\n" + stalledAddModulePatch
        defer { capture.teardown() }

        capture.attach(to: host)
        var loaded = false
        capture.prewarmIfPermitted(hasFullAccess: true) { loaded = true }
        #expect(await waitUntil(timeout: .seconds(6)) { loaded && capture.debugIsPageLoaded })
        let webView = try #require(capture.debugWebView)

        // Attempt 1 stalls inside addModule().
        let stalledAttempt = Task {
            try? await capture.startCapture(onLive: {}, onLevel: { _ in }, onError: { _ in })
        }
        var firstAddModuleEntered = false
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            if let calls = try? await webView.evaluateJavaScript("window.__addModuleCalls") as? Int, calls >= 1 {
                firstAddModuleEntered = true
                break
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(firstAddModuleEntered == true)

        // Cancel and trigger idle AudioContext reset while attempt 1's addModule() is still pending.
        capture.cancelCapture()
        _ = await stalledAttempt.value
        capture.resetAudioContextIfIdle()
        try? await Task.sleep(for: .milliseconds(30))

        // Attempt 2 must create a fresh AudioContext and go live immediately without waiting on attempt 1.
        var secondLive = false
        var chunkCount = 0
        var receivedError: String?
        try await capture.startCapture(
            onLive: { secondLive = true },
            onLevel: { _ in },
            onError: { receivedError = $0 },
            onPCMChunk: { _, _ in chunkCount += 1 }
        )
        #expect(await waitUntil(timeout: .seconds(3)) { secondLive && chunkCount >= 1 })

        // Releasing the stale promise mid-capture must not corrupt active state.
        _ = try await webView.evaluateJavaScript("if (window.__releaseStalledAddModule) window.__releaseStalledAddModule(); true;")
        #expect(await waitUntil(timeout: .seconds(2)) { chunkCount >= 2 })
        #expect(receivedError == nil)

        let result = try #require(await capture.stopCapture())
        defer { try? FileManager.default.removeItem(at: result.wavURL) }
        #expect(result.frames > 1_600)
        let energy = try AudioWAVWriter.analyzeEnergy(at: result.wavURL)
        #expect(energy.hasAudibleAudio == true)
    }

    @Test("Detaching and re-attaching a shared capture preserves the loaded WKWebView and records startup telemetry")
    func sharedCaptureReattachPreservesLoadedWebViewAndRecordsMetrics() async throws {
        let host1 = makeHostContainer()
        let host2 = makeHostContainer()
        defer {
            host1.removeFromSuperview()
            host2.removeFromSuperview()
        }

        let capture = KeyboardWebCapture()
        capture.debugAtDocumentStartScript = syntheticMicScript(disableAudioWorklet: false)
        defer { capture.teardown() }

        capture.attach(to: host1)
        var loaded = false
        capture.prewarmIfPermitted(hasFullAccess: true) { loaded = true }
        #expect(await waitUntil(timeout: .seconds(6)) { loaded && capture.debugIsPageLoaded })
        let originalWebView = try #require(capture.debugWebView)

        var live1 = false
        try await capture.startCapture(onLive: { live1 = true }, onLevel: { _ in }, onError: { _ in })
        #expect(await waitUntil(timeout: .seconds(3)) { live1 })
        try? await Task.sleep(for: .milliseconds(250))
        let result1 = try #require(await capture.stopCapture())
        defer { try? FileManager.default.removeItem(at: result1.wavURL) }
        let metrics1 = try #require(result1.startupMetrics)
        #expect(metrics1.reusedWebView == true)
        #expect(metrics1.pageWaitMs == 0)
        #expect(metrics1.watchdogRecovered == false)
        #expect((metrics1.getUserMediaMs ?? -1) >= 0)
        #expect((metrics1.audioGraphMs ?? -1) >= 0)
        #expect((metrics1.firstAudioMs ?? -1) >= 0)

        // Detach from outgoing controller host1: must keep WKWebView loaded in memory.
        capture.detach(from: host1)
        #expect(capture.debugIsPageLoaded == true)
        #expect(capture.debugWebView === originalWebView)
        #expect(originalWebView.superview == nil)

        // Attach to incoming controller host2 and start capture immediately without page reload.
        capture.attach(to: host2)
        #expect(originalWebView.superview === host2)

        var live2 = false
        var error2: String?
        try await capture.startCapture(
            onLive: { live2 = true },
            onLevel: { _ in },
            onError: { error2 = $0 }
        )
        #expect(await waitUntil(timeout: .seconds(3)) { live2 })

        // Stale host1 teardown / idle-reset must be ignored once host2 owns the shared capture.
        capture.resetAudioContextIfIdle(ifAttachedTo: host1)
        capture.detach(from: host1)
        #expect(originalWebView.superview === host2)
        #expect(capture.isBusy == true)

        try? await Task.sleep(for: .milliseconds(250))
        #expect(error2 == nil)

        let result2 = try #require(await capture.stopCapture())
        defer { try? FileManager.default.removeItem(at: result2.wavURL) }
        let metrics2 = try #require(result2.startupMetrics)
        #expect(metrics2.reusedWebView == true)
        #expect(metrics2.pageWaitMs == 0)
        #expect(metrics2.reusedAudioContext == true)
        let energy = try AudioWAVWriter.analyzeEnergy(at: result2.wavURL)
        #expect(energy.hasAudibleAudio == true)
    }

    @Test("Recreating a wedged AudioContext on resume reports reusedAudioContext as false")
    func wedgedAudioContextRecreationReportsReusedFalse() async throws {
        let host = makeHostContainer()
        defer { host.removeFromSuperview() }

        // Allow the first capture AudioContext to run normally, then stall resume() on that exact
        // context instance during Session 2 so capture must close and recreate a fresh AudioContext.
        let wedgeSecondResumePatch = """
        (function () {
          const AC = window.AudioContext || window.webkitAudioContext;
          if (!AC || !AC.prototype.resume) return;
          const origResume = AC.prototype.resume;
          let captureCtx = null;
          let resumeCount = 0;
          AC.prototype.resume = function () {
            if (!this.__isSyntheticMicCtx) {
              if (!captureCtx) {
                captureCtx = this;
              }
              if (this === captureCtx) {
                resumeCount += 1;
                if (resumeCount >= 2) {
                  return new Promise(() => {});
                }
              }
            }
            return origResume.call(this);
          };
        })();
        """

        let capture = KeyboardWebCapture()
        capture.debugAtDocumentStartScript = syntheticMicScript(disableAudioWorklet: false) + "\n" + wedgeSecondResumePatch
        defer { capture.teardown() }

        capture.attach(to: host)
        var loaded = false
        capture.prewarmIfPermitted(hasFullAccess: true) { loaded = true }
        #expect(await waitUntil(timeout: .seconds(6)) { loaded && capture.debugIsPageLoaded })

        // Session 1 creates and warms the reusable AudioContext.
        var live1 = false
        try await capture.startCapture(onLive: { live1 = true }, onLevel: { _ in }, onError: { _ in })
        #expect(await waitUntil(timeout: .seconds(3)) { live1 })
        try? await Task.sleep(for: .milliseconds(200))
        let result1 = try #require(await capture.stopCapture())
        defer { try? FileManager.default.removeItem(at: result1.wavURL) }

        // Wait briefly for Session 1's suspended context to settle so Session 2 attempts reuse,
        // hits the wedged resume() timeout, closes the wedged context, and builds a fresh one.
        try? await Task.sleep(for: .milliseconds(120))
        var live2 = false
        var error2: String?
        try await capture.startCapture(
            onLive: { live2 = true },
            onLevel: { _ in },
            onError: { error2 = $0 }
        )
        #expect(await waitUntil(timeout: .seconds(5)) { live2 })
        try? await Task.sleep(for: .milliseconds(250))
        #expect(error2 == nil)

        let result2 = try #require(await capture.stopCapture())
        defer { try? FileManager.default.removeItem(at: result2.wavURL) }
        let metrics2 = try #require(result2.startupMetrics)
        #expect(metrics2.reusedWebView == true)
        #expect(metrics2.reusedAudioContext == false)
        let energy = try AudioWAVWriter.analyzeEnergy(at: result2.wavURL)
        #expect(energy.hasAudibleAudio == true)
    }

    @Test("Lockdown Mode skips WebView prewarm and fails capture with specific message")
    func lockdownModeBlocksCaptureWithSpecificError() async {
        let host = makeHostContainer()
        defer { host.removeFromSuperview() }

        let capture = KeyboardWebCapture(isLockdownModeEnabled: { true })
        defer { capture.teardown() }

        capture.attach(to: host)

        var prewarmReadyCalled = false
        capture.prewarmIfPermitted(hasFullAccess: true) {
            prewarmReadyCalled = true
        }
        #expect(prewarmReadyCalled == true)
        #expect(capture.debugWebView == nil)

        do {
            try await capture.startCapture(onLive: {}, onLevel: { _ in }, onError: { _ in })
            Issue.record("Expected lockdownModeBlocked error when Lockdown Mode is enabled")
        } catch let error as KeyboardWebCapture.CaptureError {
            #expect(error == .lockdownModeBlocked)
            #expect(error.localizedDescription == "Lockdown Mode blocks keyboard dictation on iOS.")
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(capture.isBusy == false)
    }

    @Test("Keep Mic Ready reuses warm MediaStream without re-calling getUserMedia and releases cleanly on cooldown or hide")
    func keepMicReadyReusesStandbyStreamAndReleasesCleanly() async throws {
        let host = makeHostContainer()
        defer { host.removeFromSuperview() }

        let standbyMicScript = """
        (function () {
          window.__gumCalls = 0;
          window.__trackStopCalls = 0;
          window.__lastTrack = null;
        \(installMockGetUserMediaJS(body: """
            window.__gumCalls += 1;
            const Ctx = window.AudioContext || window.webkitAudioContext;
            const srcCtx = new Ctx();
            srcCtx.__isSyntheticMicCtx = true;
            if (srcCtx.state === 'suspended') {
              try { await srcCtx.resume(); } catch (_) {}
            }
            const osc = srcCtx.createOscillator();
            osc.type = 'sine';
            osc.frequency.value = 440;
            const gain = srcCtx.createGain();
            gain.gain.value = 0.25;
            const dest = srcCtx.createMediaStreamDestination();
            osc.connect(gain);
            gain.connect(dest);
            osc.start();
            const stream = dest.stream;
            stream.getTracks().forEach((t) => {
              window.__lastTrack = t;
              const origStop = t.stop.bind(t);
              t.stop = function () {
                window.__trackStopCalls += 1;
                try { osc.stop(); } catch (_) {}
                try { srcCtx.close(); } catch (_) {}
                origStop();
              };
            });
            return stream;
        """))
        })();
        """

        let capture = KeyboardWebCapture()
        capture.debugAtDocumentStartScript = standbyMicScript
        defer { capture.teardown() }

        capture.attach(to: host)
        var loaded = false
        capture.prewarmIfPermitted(hasFullAccess: true) { loaded = true }
        #expect(await waitUntil(timeout: .seconds(6)) { loaded && capture.debugIsPageLoaded })
        let webView = try #require(capture.debugWebView)

        // 1. First capture stops with keepMicReady: true -> enters standby without stopping the track.
        var live1 = false
        try await capture.startCapture(onLive: { live1 = true }, onLevel: { _ in }, onError: { _ in })
        #expect(await waitUntil(timeout: .seconds(4)) { live1 })
        try? await Task.sleep(for: .milliseconds(250))
        let result1 = try #require(await capture.stopCapture(keepMicReady: true))
        defer { try? FileManager.default.removeItem(at: result1.wavURL) }
        #expect(capture.isMicInStandby == true)
        #expect(capture.isBusy == false)
        #expect((try await webView.evaluateJavaScript("window.__gumCalls") as? Int) == 1)
        #expect((try await webView.evaluateJavaScript("window.__trackStopCalls") as? Int) == 0)

        // 2. Second capture reuses the standby MediaStream -> getUserMedia is NOT called again.
        var live2 = false
        try await capture.startCapture(onLive: { live2 = true }, onLevel: { _ in }, onError: { _ in })
        #expect(await waitUntil(timeout: .seconds(4)) { live2 })
        try? await Task.sleep(for: .milliseconds(250))
        let result2 = try #require(await capture.stopCapture(keepMicReady: true))
        defer { try? FileManager.default.removeItem(at: result2.wavURL) }
        let metrics2 = try #require(result2.startupMetrics)
        #expect(metrics2.reusedMicStream == true)
        #expect(metrics2.getUserMediaMs == 0)
        #expect(metrics2.reusedAudioContext == true)
        #expect((try await webView.evaluateJavaScript("window.__gumCalls") as? Int) == 1)
        #expect((try await webView.evaluateJavaScript("window.__trackStopCalls") as? Int) == 0)
        #expect((try AudioWAVWriter.analyzeEnergy(at: result2.wavURL)).hasAudibleAudio == true)
        #expect(capture.isMicInStandby == true)

        // 3. Explicit releaseStandbyMic stops the track immediately and next capture acquires fresh stream.
        capture.releaseStandbyMic()
        #expect(capture.isMicInStandby == false)
        var stopCountAfterRelease = 0
        let releaseDeadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < releaseDeadline {
            if let count = try? await webView.evaluateJavaScript("window.__trackStopCalls") as? Int, count == 1 {
                stopCountAfterRelease = count
                break
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        #expect(stopCountAfterRelease == 1)

        var live3 = false
        try await capture.startCapture(onLive: { live3 = true }, onLevel: { _ in }, onError: { _ in })
        #expect(await waitUntil(timeout: .seconds(4)) { live3 })
        try? await Task.sleep(for: .milliseconds(250))
        let result3 = try #require(await capture.stopCapture(keepMicReady: true))
        defer { try? FileManager.default.removeItem(at: result3.wavURL) }
        #expect(result3.startupMetrics?.reusedMicStream == false)
        #expect((try await webView.evaluateJavaScript("window.__gumCalls") as? Int) == 2)
        #expect(capture.isMicInStandby == true)

        // 4. External track end during standby fires onStandbyEnded and next capture recovers cleanly.
        var standbyEndedCalled = false
        capture.onStandbyEnded = { standbyEndedCalled = true }
        _ = try await webView.evaluateJavaScript("if (window.__lastTrack && window.__lastTrack.onended) { window.__lastTrack.onended(); } true;")
        #expect(await waitUntil(timeout: .seconds(3)) { standbyEndedCalled && !capture.isMicInStandby })

        // 5. Resetting audio context while in standby (e.g. keyboard disappear) stops the standby track too.
        var live4 = false
        try await capture.startCapture(onLive: { live4 = true }, onLevel: { _ in }, onError: { _ in })
        #expect(await waitUntil(timeout: .seconds(4)) { live4 })
        try? await Task.sleep(for: .milliseconds(250))
        let result4 = try #require(await capture.stopCapture(keepMicReady: true))
        defer { try? FileManager.default.removeItem(at: result4.wavURL) }
        #expect(capture.isMicInStandby == true)
        let stopCountBeforeReset = (try await webView.evaluateJavaScript("window.__trackStopCalls") as? Int) ?? 0
        capture.resetAudioContextIfIdle()
        #expect(capture.isMicInStandby == false)
        try? await Task.sleep(for: .milliseconds(100))
        let stopCountAfterReset = (try await webView.evaluateJavaScript("window.__trackStopCalls") as? Int) ?? 0
        #expect(stopCountAfterReset == stopCountBeforeReset + 1)
    }
}
