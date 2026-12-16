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

    /// Returns a document-start JS script that replaces `navigator.mediaDevices.getUserMedia`
    /// with a deterministic 440 Hz WebAudio sine stream (and optionally disables `AudioWorklet`
    /// before page prewarm so the `ScriptProcessorNode` fallback path is genuinely exercised).
    private func syntheticMicScript(disableAudioWorklet: Bool = false) -> String {
        """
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
          if (!navigator.mediaDevices) {
            try {
              Object.defineProperty(navigator, 'mediaDevices', {
                value: {},
                configurable: true
              });
            } catch (_) {}
          }
          navigator.mediaDevices.getUserMedia = async function () {
            const Ctx = window.AudioContext || window.webkitAudioContext;
            const srcCtx = new Ctx();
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
          };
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
          if (!navigator.mediaDevices) {
            try { Object.defineProperty(navigator, 'mediaDevices', { value: {}, configurable: true }); } catch (_) {}
          }
          navigator.mediaDevices.getUserMedia = async function () {
            window.__gumCalls += 1;
            const callIndex = window.__gumCalls;
            const Ctx = window.AudioContext || window.webkitAudioContext;
            const srcCtx = new Ctx();
            if (srcCtx.state === 'suspended') {
              try { await srcCtx.resume(); } catch (_) {}
            }
            const osc = srcCtx.createOscillator();
            osc.type = 'sine';
            osc.frequency.value = 440;
            const gain = srcCtx.createGain();
            gain.gain.value = callIndex === 1 ? 0.0 : 0.25;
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
          };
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
        var receivedError: String?
        try await capture.startCapture(
            onLive: { didGoLive = true },
            onLevel: { _ in },
            onError: { receivedError = $0 }
        )

        // Must NOT falsely go live on 2 blocks of digital zeros before the 450 ms watchdog recovers.
        try? await Task.sleep(for: .milliseconds(250))
        #expect(didGoLive == false)

        // After the 450 ms watchdog re-acquires getUserMedia and rebuilds AudioContext, real audio flows.
        #expect(await waitUntil(timeout: .seconds(3)) { didGoLive })
        try? await Task.sleep(for: .milliseconds(350))
        #expect(receivedError == nil)

        let webView = try #require(capture.debugWebView)
        let gumCalls = try await webView.evaluateJavaScript("window.__gumCalls") as? Int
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
          if (!navigator.mediaDevices) {
            try { Object.defineProperty(navigator, 'mediaDevices', { value: {}, configurable: true }); } catch (_) {}
          }
          navigator.mediaDevices.getUserMedia = async function () {
            const Ctx = window.AudioContext || window.webkitAudioContext;
            const srcCtx = new Ctx();
            if (srcCtx.state === 'suspended') {
              try { await srcCtx.resume(); } catch (_) {}
            }
            const osc = srcCtx.createOscillator();
            const gain = srcCtx.createGain();
            gain.gain.value = 0.0;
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
          };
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

        // Strike 2: second consecutive all-zero capture escalates and respawns a fresh WKWebView.
        var live2 = false
        try await capture.startCapture(onLive: { live2 = true }, onLevel: { _ in }, onError: { _ in })
        #expect(await waitUntil(timeout: .seconds(3)) { live2 })
        try? await Task.sleep(for: .milliseconds(250))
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
}
