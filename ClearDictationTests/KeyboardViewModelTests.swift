import AVFAudio
@testable import ClearDictationKit
import Foundation
import os
import SwiftUI
import Testing
import UIKit
@testable import ClearDictation

/// Deterministic state-machine regression tests for `KeyboardViewModel`.
@Suite("KeyboardViewModel")
@MainActor
struct KeyboardViewModelTests {

    private class MockTextProxy: NSObject, UITextDocumentProxy {
        var insertedTexts: [String] = []
        var deletedCount = 0
        var adjustedOffsets: [Int] = []
        var documentContextBeforeInput: String? = ""
        var documentContextAfterInput: String? = nil
        var selectedText: String? = nil
        var documentInputMode: UITextInputMode? = nil
        var documentIdentifier: UUID = UUID()
        var isSecureTextEntry: Bool = false
        var textContentType: UITextContentType! = nil
        var hasText: Bool { !(documentContextBeforeInput ?? "").isEmpty }

        func insertText(_ text: String) {
            insertedTexts.append(text)
            documentContextBeforeInput = (documentContextBeforeInput ?? "") + text
        }

        func deleteBackward() {
            deletedCount += 1
            if var before = documentContextBeforeInput, !before.isEmpty {
                before.removeLast()
                documentContextBeforeInput = before
            }
        }

        func adjustTextPosition(byCharacterOffset offset: Int) {
            adjustedOffsets.append(offset)
        }
        func setMarkedText(_ markedText: String, selectedRange: NSRange) {}
        func unmarkText() {}
    }

    /// Returns nil from the Objective-C getter, as UIKit does while the host's field goes away.
    private final class MissingIdentifierProxy: MockTextProxy {
        var isIdentifierMissing = false

        static let installNullableGetter: Void = {
            let getter: @convention(block) (MissingIdentifierProxy) -> NSUUID? = { proxy in
                proxy.isIdentifierMissing ? nil : proxy.stableIdentifier
            }
            class_addMethod(
                MissingIdentifierProxy.self,
                #selector(getter: UITextDocumentProxy.documentIdentifier),
                imp_implementationWithBlock(getter),
                "@@:"
            )
        }()
        let stableIdentifier = NSUUID()
    }

    @MainActor
    private final class MockAudioCapture: KeyboardAudioCapturing {
        var isBusy: Bool = false
        var isMicInStandby: Bool = false
        var onStandbyEnded: (@MainActor () -> Void)?
        var attachedView: UIView?
        var prewarmCalls = 0
        var startCalls = 0
        var stopCalls = 0
        var lastStopKeepMicReady: Bool?
        var releaseStandbyCalls = 0
        var suppressStandbyDuringStop = false
        var cancelCalls = 0
        var teardownCalls = 0

        var startError: Error?
        var autoFireLive = true
        var stopDurationSeconds: Double = 1.2
        var stopSampleAmplitude: Double = 12_000.0
        var stopMaxPeak: Float = 0.36
        var holdStartUntilResumed = false
        var drain: AsyncStream<Void>?
        var lastWavURL: URL?
        var resetAudioContextCalls = 0

        private var pendingStartResume: CheckedContinuation<Void, Error>?
        private var storedOnLive: (@MainActor () -> Void)?
        private var storedOnError: (@MainActor (String) -> Void)?

        func attach(to view: UIView) {
            attachedView = view
        }

        func prewarmIfPermitted(hasFullAccess: Bool, onReady: (@MainActor () -> Void)?) {
            prewarmCalls += 1
            onReady?()
        }

        func startCapture(
            onLive: @escaping @MainActor () -> Void,
            onLevel: @escaping @MainActor (Float) -> Void,
            onError: @escaping @MainActor (String) -> Void,
            onPCMChunk: (@MainActor (Data, Double) -> Void)?
        ) async throws {
            startCalls += 1
            isBusy = true
            storedOnLive = onLive
            storedOnError = onError

            if holdStartUntilResumed {
                try await withCheckedThrowingContinuation { cont in
                    pendingStartResume = cont
                }
            }

            if let startError {
                isBusy = false
                throw startError
            }

            if autoFireLive {
                onLive()
            }
        }

        func resumePendingStart(with result: Result<Void, Error>) {
            guard let cont = pendingStartResume else { return }
            pendingStartResume = nil
            if case .failure = result {
                isBusy = false
            }
            cont.resume(with: result)
        }

        func triggerLive() {
            storedOnLive?()
        }

        func stopCapture() async -> KeyboardWebCapture.CaptureResult? {
            await stopCapture(keepMicReady: false)
        }

        func stopCapture(keepMicReady: Bool) async -> KeyboardWebCapture.CaptureResult? {
            stopCalls += 1
            lastStopKeepMicReady = keepMicReady
            suppressStandbyDuringStop = !keepMicReady
            if let drain { for await _ in drain {} }
            isBusy = false
            isMicInStandby = keepMicReady && !suppressStandbyDuringStop
            suppressStandbyDuringStop = false
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("mock-capture-\(UUID().uuidString).wav")
            guard let writer = try? AudioWAVWriter(url: url, sampleRate: 16_000) else {
                return nil
            }
            // Write 16 kHz mono sine wave (or digital silence when stopSampleAmplitude == 0).
            let frames = max(1, Int(16_000 * stopDurationSeconds))
            var pcm = Data(capacity: frames * 2)
            for i in 0..<frames {
                let sample = Int16(sin(Double(i) * 2.0 * .pi * 440.0 / 16_000.0) * stopSampleAmplitude)
                var le = sample.littleEndian
                Swift.withUnsafeBytes(of: &le) { pcm.append(contentsOf: $0) }
            }
            writer.append(pcm16Data: pcm)
            let stats = writer.finish()
            lastWavURL = url
            return KeyboardWebCapture.CaptureResult(
                wavURL: url,
                frames: stats.frames,
                durationSeconds: stats.durationSeconds,
                maxPeak: stopMaxPeak
            )
        }

        func cancelCapture() {
            cancelCalls += 1
            isBusy = false
            isMicInStandby = false
            resumePendingStart(with: .failure(KeyboardWebCapture.CaptureError.cancelled))
        }

        func releaseStandbyMic() {
            releaseStandbyCalls += 1
            isMicInStandby = false
            if isBusy {
                suppressStandbyDuringStop = true
            }
        }

        func resetAudioContextIfIdle() {
            resetAudioContextCalls += 1
            isMicInStandby = false
        }

        func teardown() {
            teardownCalls += 1
            isBusy = false
            isMicInStandby = false
        }
    }

    private func makeIsolatedStore() -> (store: DictationSettingsStore, suiteName: String) {
        let suite = "test.cleardictation.vm.\(UUID().uuidString)"
        let store = DictationSettingsStore(suiteName: suite)
        var cfg = DictationConfig.default
        cfg.provider = .applePrivateCloud
        cfg.hapticsEnabled = false
        cfg.saveHistory = false
        cfg.autoStartOnOpen = false
        store.saveConfig(cfg)
        return (store, suite)
    }

    private func waitUntil(
        timeout: Duration = .seconds(10),
        condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(15))
        }
        return condition()
    }

    @Test("Quick tap inserts cleaned text without changing saved dictations when history is off")
    func quickTapHandsFreeEndToEnd() async {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let previous = DictationHistoryItem(
            rawTranscript: "earlier note", cleanedText: "Earlier note.",
            provider: .applePrivateCloud, model: "Apple Private Cloud",
            transcriptionMs: 40, cleanupMs: 60
        )
        store.appendHistory(previous)

        let capture = MockAudioCapture()
        capture.autoFireLive = false
        let proxy = MockTextProxy()

        let vm = KeyboardViewModel(
            settingsStore: store,
            webCapture: capture,
            localTranscriber: { _, _ in "hello um world" },
            privateCloudCleaner: { _, _ in "Hello, world." }
        )
        vm.bind(
            proxyProvider: { proxy },
            advanceInputMode: {},
            handleInputModeList: { _, _ in }
        )
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)

        // Quick tap: press down and release immediately (< 0.35 s) while still connecting.
        vm.beginHoldToTalk()
        #expect(vm.state == .connecting(locked: false))
        vm.endHoldToTalk()
        #expect(vm.state == .connecting(locked: true))

        // Capture reaches live state -> must enter locked recording.
        #expect(await waitUntil { capture.startCalls == 1 })
        capture.triggerLive()
        if case .recording(_, let locked) = vm.state {
            #expect(locked == true)
        } else {
            Issue.record("Expected locked recording, got \(vm.state)")
        }

        // User taps Done -> transcribes, cleans up, inserts text.
        vm.finishRecording()
        #expect(await waitUntil {
            if case .inserted(.cleaned) = vm.state { return true }
            return false
        })
        #expect(proxy.insertedTexts == ["Hello, world."])
        #expect(store.loadHistory() == [previous])
        #expect(vm.canUndoLastDictation == true)

        vm.undoLastDictation()
        #expect(proxy.documentContextBeforeInput == "")
        #expect(vm.state == .idle)
    }

    @Test("Hold-to-Talk stays unlocked while held and stops automatically on release")
    func holdToTalkReleaseStopsAndInserts() async {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let capture = MockAudioCapture()
        let proxy = MockTextProxy()

        let vm = KeyboardViewModel(
            settingsStore: store,
            webCapture: capture,
            localTranscriber: { _, _ in "testing hold to talk" },
            privateCloudCleaner: { _, _ in "Testing hold to talk." }
        )
        vm.bind(
            proxyProvider: { proxy },
            advanceInputMode: {},
            handleInputModeList: { _, _ in }
        )
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)

        vm.beginHoldToTalk()
        #expect(await waitUntil {
            if case .recording(_, let locked) = vm.state { return !locked }
            return false
        })

        // Hold past the 0.35s quick-tap threshold, then release.
        try? await Task.sleep(for: .milliseconds(400))
        vm.endHoldToTalk()

        #expect(await waitUntil {
            if case .inserted(.cleaned) = vm.state { return true }
            return false
        })
        #expect(proxy.insertedTexts == ["Testing hold to talk."])
    }

    @Test("Cancelled capture never leaves keyboard frozen on Starting…")
    func cancelledCaptureResetsToIdle() async {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let capture = MockAudioCapture()
        capture.startError = KeyboardWebCapture.CaptureError.cancelled

        let vm = KeyboardViewModel(
            settingsStore: store,
            webCapture: capture,
            localTranscriber: { _, _ in "" }
        )
        vm.bind(proxyProvider: { nil }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)

        vm.toggleHandsFreeLock()
        #expect(await waitUntil { vm.state == .idle })
    }

    @Test("Capture timeout surfaces an error instead of hanging on Starting…")
    func captureTimeoutTransitionsToError() async {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let capture = MockAudioCapture()
        capture.startError = KeyboardWebCapture.CaptureError.startTimedOut

        let vm = KeyboardViewModel(
            settingsStore: store,
            webCapture: capture,
            localTranscriber: { _, _ in "" }
        )
        vm.bind(proxyProvider: { nil }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)

        vm.toggleHandsFreeLock()
        #expect(await waitUntil {
            if case .error(let msg) = vm.state {
                return msg.contains("Microphone")
            }
            return false
        })
    }

    @Test("Lockdown Mode capture error surfaces specific message instead of generic mic error")
    func lockdownModeSurfacesSpecificError() async {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let capture = MockAudioCapture()
        capture.startError = KeyboardWebCapture.CaptureError.lockdownModeBlocked

        let vm = KeyboardViewModel(
            settingsStore: store,
            webCapture: capture,
            localTranscriber: { _, _ in "" }
        )
        vm.bind(proxyProvider: { nil }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)

        vm.toggleHandsFreeLock()
        #expect(await waitUntil {
            vm.state == .error("Lockdown Mode blocks keyboard dictation on iOS.")
        })
    }

    @Test("Auto-start on keyboard open starts locked recording and skips when held dictation exists")
    func autoStartBehavior() async {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var cfg = store.loadConfig()
        cfg.autoStartOnOpen = true
        store.saveConfig(cfg)

        let capture = MockAudioCapture()
        let vm = KeyboardViewModel(
            settingsStore: store,
            webCapture: capture,
            localTranscriber: { _, _ in "" },
            autoStartDelay: .milliseconds(20)
        )
        vm.bind(proxyProvider: { nil }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)
        vm.handleDidAppear()

        #expect(await waitUntil {
            if case .recording(_, let locked) = vm.state { return locked }
            return false
        })

        // Dismiss cancels active capture cleanly.
        vm.handleDisappear()
        #expect(vm.state == .idle)
        #expect(capture.cancelCalls == 1)

        // When a held dictation exists, auto-start must NOT hijack the screen.
        store.saveHeldDictation("Previous unsent text")
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)
        vm.handleDidAppear()
        try? await Task.sleep(for: .milliseconds(80))
        #expect(vm.state == .idle)
        #expect(vm.heldDictation?.text == "Previous unsent text")
    }

    @Test("Dismissing mid-transcription preserves cleaned result as HeldDictation")
    func dismissDuringProcessingSavesHeldDictation() async {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let capture = MockAudioCapture()
        let proxy = MockTextProxy()

        let vm = KeyboardViewModel(
            settingsStore: store,
            webCapture: capture,
            localTranscriber: { _, _ in
                try await Task.sleep(for: .milliseconds(120))
                return "saved while dismissed"
            },
            privateCloudCleaner: { _, _ in "Saved while dismissed." }
        )
        vm.bind(proxyProvider: { proxy }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)

        vm.toggleHandsFreeLock()
        #expect(await waitUntil { vm.state.isRecording })
        vm.finishRecording()
        #expect(vm.state.isProcessing)

        // Dismiss keyboard while pipeline is in flight.
        vm.handleDisappear()

        #expect(await waitUntil { vm.heldDictation?.text == "Saved while dismissed." })
        #expect(proxy.insertedTexts.isEmpty)
        #expect(store.loadHeldDictation()?.text == "Saved while dismissed.")
    }

    @Test("Memory warning tears down idle capture but preserves active recording")
    func memoryWarningRespectsActiveCapture() async {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let capture = MockAudioCapture()
        let vm = KeyboardViewModel(
            settingsStore: store,
            webCapture: capture,
            localTranscriber: { _, _ in "" }
        )
        vm.bind(proxyProvider: { nil }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)

        // Idle -> teardown allowed.
        vm.handleMemoryWarning()
        #expect(capture.teardownCalls == 1)

        // Active capture -> teardown must NOT kill the live microphone.
        vm.toggleHandsFreeLock()
        #expect(await waitUntil { vm.state.isRecording })
        vm.handleMemoryWarning()
        #expect(capture.teardownCalls == 1)
    }

    @Test("PCC prewarm triggers only on active PCC recording and clears on style change, memory warning, and teardown")
    func pccPrewarmAndInvalidationLifecycle() async {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var cfg = store.loadConfig()
        cfg.provider = .applePrivateCloud
        cfg.autoStartOnOpen = false
        store.saveConfig(cfg)

        final class Counter: @unchecked Sendable {
            var prewarmConfigs: [DictationConfig] = []
            var clearCount = 0
        }
        let counter = Counter()
        let capture = MockAudioCapture()

        let vm = KeyboardViewModel(
            settingsStore: store,
            webCapture: capture,
            localTranscriber: { _, _ in "" },
            privateCloudPrewarmer: { counter.prewarmConfigs.append($0) },
            privateCloudCacheClearer: { counter.clearCount += 1 }
        )
        vm.bind(proxyProvider: { nil }, advanceInputMode: {}, handleInputModeList: { _, _ in })

        // Passive appear without auto-start must NOT prewarm (protects Apple PCC burst rate limit).
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)
        vm.handleDidAppear()
        try? await Task.sleep(for: .milliseconds(40))
        #expect(counter.prewarmConfigs.isEmpty)

        // Starting active recording with PCC triggers prewarm once.
        vm.toggleHandsFreeLock()
        #expect(await waitUntil { vm.state.isRecording })
        #expect(counter.prewarmConfigs.count == 1)
        #expect(counter.prewarmConfigs.first?.provider == .applePrivateCloud)
        vm.cancelActiveOperation()

        // Style change clears cached session.
        vm.selectStyle(.conciseChat)
        #expect(counter.clearCount == 1)

        // Switching to Clear Local must NOT trigger PCC prewarm on record start.
        var onDeviceCfg = store.loadConfig()
        onDeviceCfg.provider = .localCleanup
        store.saveConfig(onDeviceCfg)
        let vmOnDevice = KeyboardViewModel(
            settingsStore: store,
            webCapture: MockAudioCapture(),
            localTranscriber: { _, _ in "" },
            privateCloudPrewarmer: { counter.prewarmConfigs.append($0) },
            privateCloudCacheClearer: { counter.clearCount += 1 }
        )
        vmOnDevice.bind(proxyProvider: { nil }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        vmOnDevice.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)
        vmOnDevice.toggleHandsFreeLock()
        #expect(counter.prewarmConfigs.count == 1)
        vmOnDevice.cancelActiveOperation()

        // Memory warning and teardown both clear prewarmed cache.
        vm.handleMemoryWarning()
        #expect(counter.clearCount == 2)
        vm.teardown()
        #expect(counter.clearCount == 3)

        // With autoStartOnOpen enabled, PCC prewarm fires once active recording starts (after
        // handleDidAppear), avoiding premature viewWillAppear prewarm calls before the extension is active.
        var autoCfg = store.loadConfig()
        autoCfg.provider = .applePrivateCloud
        autoCfg.autoStartOnOpen = true
        store.saveConfig(autoCfg)
        let autoCounter = Counter()
        let vmAuto = KeyboardViewModel(
            settingsStore: store,
            webCapture: MockAudioCapture(),
            localTranscriber: { _, _ in "" },
            privateCloudPrewarmer: { autoCounter.prewarmConfigs.append($0) },
            privateCloudCacheClearer: { autoCounter.clearCount += 1 },
            autoStartDelay: .milliseconds(10)
        )
        vmAuto.bind(proxyProvider: { nil }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        vmAuto.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)
        #expect(autoCounter.prewarmConfigs.isEmpty)
        vmAuto.handleDidAppear()
        #expect(await waitUntil { vmAuto.state.isRecording })
        #expect(autoCounter.prewarmConfigs.count == 1)
        vmAuto.cancelActiveOperation()
    }

    @Test("Saved history records the Cohere Nano transcription engine used")
    func historyRecordsActualTranscriptionEngine() async {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var cfg = store.loadConfig()
        cfg.transcriptionEngine = .cohereNano
        cfg.provider = .applePrivateCloud
        cfg.saveHistory = true
        store.saveConfig(cfg)

        let capture = MockAudioCapture()
        let proxy = MockTextProxy()

        let vm = KeyboardViewModel(
            settingsStore: store,
            webCapture: capture,
            localTranscriberWithEngine: { _, _ in
                LocalTranscriptionOutput(text: "um engine check", engine: .cohereNano)
            },
            privateCloudCleaner: { _, _ in "Engine check." },
            privateCloudPrewarmer: { _ in }
        )
        vm.bind(proxyProvider: { proxy }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)

        vm.toggleHandsFreeLock()
        #expect(await waitUntil { vm.state.isRecording })
        vm.finishRecording()

        #expect(await waitUntil { proxy.insertedTexts == ["Engine check."] })
        let saved = store.loadHistory()
        #expect(saved.count == 1)
        #expect(saved[0].transcriptionEngine == .cohereNano)
        #expect(saved[0].model == "Apple Private Cloud")
    }

    @Test("ChatGPT inserts local speech cleanup and saves its provider without checking an API key")
    func chatGPTKeyboard() async throws {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        var cfg = store.loadConfig()
        cfg.provider = .chatGPT
        cfg.transcriptionEngine = .appleSpeech
        cfg.saveHistory = true
        store.saveConfig(cfg)
        let proxy = MockTextProxy()
        let vm = KeyboardViewModel(
            settingsStore: store,
            webCapture: MockAudioCapture(),
            localTranscriber: { _, _ in "hey um alex" },
            openAICleaner: { raw, config in
                #expect(raw == "hey um alex")
                #expect(config.provider == .chatGPT)
                return ("Hey Alex.", nil)
            },
            openAIKeyChecker: { Issue.record("Unexpected API key check"); return false }
        )
        vm.bind(proxyProvider: { proxy }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)
        vm.toggleHandsFreeLock()
        try #require(await waitUntil { vm.state.isRecording })
        vm.finishRecording()
        try #require(await waitUntil { proxy.insertedTexts == ["Hey Alex."] })
        let item = try #require(store.loadHistory().first)
        #expect(item.provider == .chatGPT)
        #expect(item.transcriptionEngine == .appleSpeech)
        #expect(item.model == "ChatGPT (gpt-6.2-sol)")
    }

    @Test("Soft microphone peaks move the wave while silence and very low noise stay flat")
    func waveformSensitivity() {
        let energy = KeyboardViewModel.waveformEnergy(for:)
        #expect(energy(0) == 0)
        #expect(energy(0.005) == 0)
        // A 1% peak used to disappear. It should open the strands visibly
        // without using up the range needed for normally spoken syllables.
        let quiet = sqrt(energy(0.01))
        #expect(quiet > 0.15 && quiet < 0.35)
        #expect(energy(0.01) < energy(0.05))
        #expect(energy(0.05) < energy(0.15))
        #expect(energy(0.15) < energy(0.35))
        #expect(energy(0.35) < energy(1))
        #expect(energy(1) == 1)
    }

    @Test("Voice trace follows a new peak from the center out, with no jump at a sample boundary")
    func voiceTracePropagation() {
        let soft = KeyboardViewModel.waveformEnergy(for: 0.01)
        let peak: [Float] = [0, 0, soft]
        let next: [Float] = [0, soft, 0]
        #expect(VoiceTrace.energy([], age: 0, fraction: 1) == 0)
        #expect(VoiceTrace.energy([0], age: 0, fraction: 1) == 0)
        #expect(VoiceTrace.energy([1], age: 0, fraction: 1) == 1)
        let rising = VoiceTrace.energy(peak, age: 0, fraction: 0.5)
        let crest = VoiceTrace.energy(peak, age: 0, fraction: 1)
        #expect(rising > 0 && rising < crest)
        #expect(crest == VoiceTrace.energy(next, age: 0, fraction: 0))
        #expect(crest == VoiceTrace.energy(next, age: 1, fraction: 1))
        #expect(VoiceTrace.energy(next, age: 0, fraction: 1) == 0)
    }

    @Test("The first audible peak snaps to full height, then levels interpolate even after silence")
    func voiceTraceFirstPeak() {
        var timing = VoiceTrace.LevelTiming()
        let now = Date.now
        timing.receive(0, at: now)
        timing.receive(0.4, at: now)
        #expect(timing.fraction(at: now) == 1)
        timing.receive(0, at: now)
        #expect(timing.fraction(at: now) == 0)
        #expect(abs(timing.fraction(at: now.addingTimeInterval(0.025)) - 0.5) < 0.001)
        timing.receive(0.8, at: now)
        #expect(timing.fraction(at: now) == 0)
        #expect(timing.fraction(at: now.addingTimeInterval(0.051)) == 1)
    }

    @Test("Listening has a subtle idle wave and keeps the original peak height")
    func voiceTraceListeningBaseline() {
        let halfHeight = 39.0 / 2 - 1
        let idle = VoiceTrace.listeningAmplitude(for: 0) * halfHeight
        #expect((1...1.5).contains(idle))
        #expect(abs(VoiceTrace.listeningAmplitude(for: 1) - 0.975) < 0.001)
    }

    @Test("The waveform stays monochrome and visible in both keyboard appearances",
          arguments: [ColorScheme.dark, .light], [VoiceTrace.Phase.resting, .listening, .processing])
    func waveformAppearance(scheme: ColorScheme, phase: VoiceTrace.Phase) throws {
        let trace = VoiceTrace(phase: phase, levels: [])
            .frame(width: 332, height: 39)
            .environment(\.colorScheme, scheme)
        let image = try #require(ImageRenderer(content: trace).cgImage)
        let rowBytes = image.width * 4
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        var pixels = [UInt8](repeating: 0, count: rowBytes * image.height)
        try pixels.withUnsafeMutableBytes { bytes in
            let context = try #require(CGContext(
                data: bytes.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: rowBytes, space: space,
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        let offsets = stride(from: 0, to: pixels.count, by: 4)
        // Gradient dithering can accumulate at crossings. Keep the total channel
        // spread below 1% of the visible trace, excluding transparent padding.
        var spread = 0
        var coverage = 0
        for i in offsets {
            let r = pixels[i], g = pixels[i + 1], b = pixels[i + 2]
            spread += Int(max(r, g, b) - min(r, g, b))
            coverage += Int(pixels[i + 3])
        }
        #expect(spread * 100 < coverage)
        // The bitmap is premultiplied. Look for bright ink on dark and dark ink on light.
        #expect(offsets.contains { i in
            let alpha = Int(pixels[i + 3])
            let ink = Int(pixels[i])
            return alpha > 96 && (scheme == .dark ? ink * 2 > alpha : ink * 2 < alpha)
        })
        guard phase == .listening else { return }
        // Before the first microphone sample, the center half still needs an unbroken stroke.
        let center = image.width / 4 ..< image.width * 3 / 4
        #expect(center.allSatisfy { x in
            (0..<image.height).contains { y in pixels[y * rowBytes + 4 * x + 3] > 64 }
        })
    }

    @Test("KeyboardUtilityLayout aligns Globe center to Apple keyboard across all four iPhone Duo poses")
    func keyboardUtilityLayoutMatchesDuoPoses() {
        // 1. iPhone Duo Closed Portrait (466x678 screen; view origin x=7, y=491, w=452, h=154)
        let closedPortrait = KeyboardUtilityLayout.resolve(
            containerWidth: 452,
            needsInputModeSwitchKey: true,
            isLandscape: false
        )
        #expect(closedPortrait.pose == .duoClosedPortrait)
        #expect(closedPortrait.showsBottomUndoAndGlobe)
        #expect(closedPortrait.globeCenterX == 65.5) // screen cx = 7 + 65.5 = 72.5 (Apple: 72.5)
        #expect(closedPortrait.keyRowCenterFromBottom == 29.5) // screen cy = 645 - 29.5 = 615.5..616.5

        // 2. iPhone Duo Closed Landscape (678x466 screen; view origin x=75, y=296, w=528, h=154)
        let closedLandscape = KeyboardUtilityLayout.resolve(
            containerWidth: 528,
            needsInputModeSwitchKey: true,
            isLandscape: true
        )
        #expect(closedLandscape.pose == .duoClosedLandscape)
        #expect(closedLandscape.showsBottomUndoAndGlobe)
        #expect(closedLandscape.globeCenterX == 80.0) // screen cx = 75 + 80.0 = 155.0 (Apple: 155.0)
        #expect(closedLandscape.keyRowCenterFromBottom == 21.0) // screen cy = 450 - 21.0 = 429.0 (Apple: 429.0)

        // 3. iPhone Duo Open Portrait (669x951 screen; view origin x=7, y=727, w=655, h=154)
        let openPortrait = KeyboardUtilityLayout.resolve(
            containerWidth: 655,
            needsInputModeSwitchKey: true,
            isLandscape: false
        )
        #expect(openPortrait.pose == .duoOpenPortrait)
        #expect(openPortrait.showsBottomUndoAndGlobe)
        #expect(openPortrait.globeCenterX == 96.5) // screen cx = 7 + 96.5 = 103.5 (Apple: 103.5)
        #expect(openPortrait.keyRowCenterFromBottom == 26.0) // screen cy = 881 - 26.0 = 855.0 (Apple: 855.0)

        // 4. iPhone Duo Open Landscape (951x669 screen; view origin x=75, y=499, w=801, h=154)
        let openLandscape = KeyboardUtilityLayout.resolve(
            containerWidth: 801,
            needsInputModeSwitchKey: true,
            isLandscape: true
        )
        #expect(openLandscape.pose == .duoOpenLandscape)
        #expect(openLandscape.showsBottomUndoAndGlobe)
        #expect(openLandscape.globeCenterX == 116.0) // screen cx = 75 + 116.0 = 191.0 (Apple: 191.0)
        #expect(openLandscape.keyRowCenterFromBottom == 23.5) // screen cy = 653 - 23.5 = 629.5 (Apple: 629.5)

        // Verify generous spacebar width remains in every Duo pose.
        for (width, layout) in [
            (CGFloat(452), closedPortrait),
            (CGFloat(528), closedLandscape),
            (CGFloat(655), openPortrait),
            (CGFloat(801), openLandscape),
        ] {
            #expect(layout.globePointSize == 20)
            let fixedWidth =
                (layout.outerHorizontalInset * 2) +
                layout.undoWidth +
                layout.globeWidth +
                layout.returnWidth +
                layout.backspaceWidth +
                (layout.keySpacing * 4)
            let spaceWidth = width - fixedWidth
            #expect(spaceWidth >= 200)
        }
    }

    @Test("KeyboardUtilityLayout preserves compact layout on Face ID slab iPhones without in-keyboard Globe")
    func keyboardUtilityLayoutPreservesSlabNoGlobeLayout() {
        let slab = KeyboardUtilityLayout.resolve(
            containerWidth: 402,
            needsInputModeSwitchKey: false,
            isLandscape: false
        )
        #expect(slab.pose == .standardNoGlobe)
        #expect(!slab.showsBottomUndoAndGlobe)
        #expect(slab.globeCenterX == nil)
        #expect(slab.outerHorizontalInset == 12)
        #expect(slab.stageHorizontalInset == 12)
        #expect(slab.keyHeight == 42)
        #expect(slab.bottomPadding == 8)
        #expect(slab.returnWidth == 56)
        #expect(slab.backspaceWidth == 44)

        let compact = KeyboardUtilityLayout.resolve(
            containerWidth: 375,
            needsInputModeSwitchKey: true,
            isLandscape: false
        )
        #expect(compact.pose == .compactPortrait)
        #expect(compact.showsBottomUndoAndGlobe)
        #expect(compact.globeCenterX == 67.0)
    }

    @Test("KeyboardViewModel updates layout metrics across fold and orientation transitions")
    func layoutMetricsUpdatesTrackOrientationAndGlobeRequirement() {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let vm = KeyboardViewModel(settingsStore: store, webCapture: MockAudioCapture())
        #expect(vm.needsInputModeSwitchKey)
        #expect(!vm.isLandscape)

        vm.handleLayoutMetricsChanged(needsInputModeSwitchKey: true, isLandscape: true)
        #expect(vm.needsInputModeSwitchKey)
        #expect(vm.isLandscape)

        vm.handleLayoutMetricsChanged(needsInputModeSwitchKey: false, isLandscape: false)
        #expect(!vm.needsInputModeSwitchKey)
        #expect(!vm.isLandscape)
    }

    @Test("StreamingInsertionSession applies incremental deltas with smart spacing, reconciles divergence, and rolls back cleanly")
    func streamingInsertionSessionBehavior() {
        // 1. Happy path: smart spacing at chunk 1, monotonic deltas, exact finalize, late partials ignored.
        let proxy = MockTextProxy()
        proxy.documentContextBeforeInput = "Hey"
        let session = KeyboardViewModel.StreamingInsertionSession(documentIdentifier: proxy.documentIdentifier)

        session.applyPartial("Alex, please", to: proxy)
        #expect(proxy.documentContextBeforeInput == "Hey Alex, please")
        session.applyPartial("Alex, please send the invoice", to: proxy)
        #expect(proxy.documentContextBeforeInput == "Hey Alex, please send the invoice")

        let finalInserted = session.finalize(with: "Alex, please send the invoice.", on: proxy)
        #expect(finalInserted == " Alex, please send the invoice.")
        #expect(proxy.documentContextBeforeInput == "Hey Alex, please send the invoice.")

        // Late partial arriving after finalize must be ignored.
        session.applyPartial("Alex, please send the invoice. EXTRA", to: proxy)
        #expect(proxy.documentContextBeforeInput == "Hey Alex, please send the invoice.")

        // 2. Mid-stream divergence / fallback reconciliation replaces differing tail minimally.
        let fallbackProxy = MockTextProxy()
        fallbackProxy.documentContextBeforeInput = "Note:"
        let fallbackSession = KeyboardViewModel.StreamingInsertionSession(documentIdentifier: fallbackProxy.documentIdentifier)
        fallbackSession.applyPartial("Partial cloud text", to: fallbackProxy)
        #expect(fallbackProxy.documentContextBeforeInput == "Note: Partial cloud text")
        let reconciled = fallbackSession.finalize(with: "Raw fallback text", on: fallbackProxy)
        #expect(reconciled == " Raw fallback text")
        #expect(fallbackProxy.documentContextBeforeInput == "Note: Raw fallback text")

        // 3. Cancellation rollback deletes everything streamed so far.
        let cancelProxy = MockTextProxy()
        cancelProxy.documentContextBeforeInput = "Start"
        let cancelSession = KeyboardViewModel.StreamingInsertionSession(documentIdentifier: cancelProxy.documentIdentifier)
        cancelSession.applyPartial("halfway streamed", to: cancelProxy)
        #expect(cancelProxy.documentContextBeforeInput == "Start halfway streamed")
        cancelSession.rollback(on: cancelProxy)
        #expect(cancelProxy.documentContextBeforeInput == "Start")
        #expect(!cancelSession.hasInserted)
    }

    @Test("Live text that pauses after a space keeps that space when the rest arrives")
    func streamingKeepsSpaceAfterPause() {
        for before in ["", "Hey", "Hey "] {
            let proxy = MockTextProxy()
            proxy.documentContextBeforeInput = before
            let session = KeyboardViewModel.StreamingInsertionSession(documentIdentifier: proxy.documentIdentifier)
            session.applyPartial("send ", to: proxy)
            session.applyPartial("send it to ", to: proxy)
            _ = session.finalize(with: "send it to 18 juniper lane", on: proxy)
            let gap = before == "Hey" ? " " : ""
            #expect(proxy.documentContextBeforeInput == before + gap + "send it to 18 juniper lane")
            #expect(proxy.deletedCount == 0)
        }
    }

    @Test("Keyboard dictates smoothly and inserts raw transcript when AI cleanup is unavailable on device")
    func nonAppleIntelligenceDeviceDictatesWithRawFallback() async {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var cfg = store.loadConfig()
        cfg.provider = .applePrivateCloud
        cfg.saveHistory = true
        store.saveConfig(cfg)

        let capture = MockAudioCapture()
        let proxy = MockTextProxy()

        let vm = KeyboardViewModel(
            settingsStore: store,
            webCapture: capture,
            localTranscriberWithEngine: { _, _ in
                LocalTranscriptionOutput(text: "Quick note from iPhone 15", engine: .cohereNano)
            },
            privateCloudCleaner: { _, _ in
                throw ApplePrivateCloudCleanupError.unavailable(.deviceNotEligible)
            },
            privateCloudPrewarmer: { _ in }
        )
        vm.bind(proxyProvider: { proxy }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: false)

        // Full Access is enabled -> setupIssue must stay nil even when Apple cleanup isn't eligible.
        #expect(vm.setupIssue == nil)

        vm.toggleHandsFreeLock()
        #expect(await waitUntil { vm.state.isRecording })
        vm.finishRecording()

        #expect(await waitUntil {
            if case .inserted(.rawFallback) = vm.state { return true }
            return false
        })
        #expect(proxy.insertedTexts == ["Quick note from iPhone 15"])

        let saved = store.loadHistory()
        #expect(saved.count == 1)
        #expect(saved[0].transcriptionEngine == .cohereNano)
        #expect(saved[0].model == "Raw (On-Device)")
        #expect(saved[0].cleanupMs == 0)
        #expect(saved[0].fallbackReason == .unavailable)
        #expect(saved[0].fallbackDetail == "Not supported on this device")
        #expect(saved[0].attemptedCloudMs != nil)
    }

    @Test("Private Cloud timeout falls back to raw transcript or Apple On-Device based on user toggle")
    func privateCloudTimeoutFallsBackCleanly() async {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        // 1. Default toggle OFF -> inserts raw transcript with .rawFallback status.
        var cfg = store.loadConfig()
        cfg.provider = .applePrivateCloud
        cfg.fallbackToAppleOnDeviceCleanup = false
        cfg.saveHistory = true
        store.saveConfig(cfg)

        let rawProxy = MockTextProxy()
        let rawVM = KeyboardViewModel(
            settingsStore: store,
            webCapture: MockAudioCapture(),
            localTranscriberWithEngine: { _, _ in
                LocalTranscriptionOutput(text: "um checking weak cell fallback", engine: .cohereNano)
            },
            localCleaner: { _, _ in "Should not run when toggle is off." },
            privateCloudCleaner: { _, _ in
                throw ApplePrivateCloudCleanupError.recoverableFallback("Private Cloud timed out waiting for first token.")
            },
            privateCloudPrewarmer: { _ in }
        )
        rawVM.bind(proxyProvider: { rawProxy }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        rawVM.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: false)

        rawVM.toggleHandsFreeLock()
        #expect(await waitUntil { rawVM.state.isRecording })
        rawVM.finishRecording()

        #expect(await waitUntil {
            if case .inserted(.rawFallback) = rawVM.state { return true }
            return false
        })
        #expect(rawProxy.insertedTexts == ["um checking weak cell fallback"])
        let rawHistory = store.loadHistory().first
        #expect(rawHistory?.model == "Raw (On-Device)")
        #expect(rawHistory?.fallbackReason == .timeout)
        #expect(rawHistory?.fallbackDetail == "Private Cloud timed out waiting for first token.")
        #expect(rawHistory?.attemptedCloudMs != nil)

        // 2. Toggle ON -> runs Apple On-Device fallback and reports .onDeviceFallback.
        cfg.fallbackToAppleOnDeviceCleanup = true
        store.saveConfig(cfg)

        let onDeviceProxy = MockTextProxy()
        let onDeviceVM = KeyboardViewModel(
            settingsStore: store,
            webCapture: MockAudioCapture(),
            localTranscriberWithEngine: { _, _ in
                LocalTranscriptionOutput(text: "um checking weak cell fallback", engine: .cohereNano)
            },
            localCleaner: { _, _ in "Checking weak cell fallback." },
            privateCloudCleaner: { _, _ in
                throw ApplePrivateCloudCleanupError.recoverableFallback("Private Cloud timed out waiting for first token.")
            },
            privateCloudPrewarmer: { _ in }
        )
        onDeviceVM.bind(proxyProvider: { onDeviceProxy }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        onDeviceVM.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: false)

        onDeviceVM.toggleHandsFreeLock()
        #expect(await waitUntil { onDeviceVM.state.isRecording })
        onDeviceVM.finishRecording()

        #expect(await waitUntil {
            if case .inserted(.onDeviceFallback) = onDeviceVM.state { return true }
            return false
        })
        #expect(onDeviceProxy.insertedTexts == ["Checking weak cell fallback."])
        let onDeviceHistory = store.loadHistory().first
        #expect(onDeviceHistory?.model == "Apple On-Device (Fallback)")
        #expect(onDeviceHistory?.fallbackReason == .timeout)
        #expect(onDeviceHistory?.fallbackDetail == "Private Cloud timed out waiting for first token.")
        #expect(onDeviceHistory?.attemptedCloudMs != nil)

        // When Clear Local runs as the offline fallback, History distinguishes it from Apple On-Device.
        let clearLocalProxy = MockTextProxy()
        let clearLocalVM = KeyboardViewModel(
            settingsStore: store,
            webCapture: MockAudioCapture(),
            localTranscriberWithEngine: { _, _ in
                LocalTranscriptionOutput(text: "um checking clear local fallback", engine: .cohereNano)
            },
            localCleanupCleaner: { _, _ in "Checking Clear Local fallback." },
            privateCloudCleaner: { _, _ in
                throw ApplePrivateCloudCleanupError.recoverableFallback("No internet connection.")
            },
            privateCloudPrewarmer: { _ in }
        )
        clearLocalVM.bind(proxyProvider: { clearLocalProxy }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        clearLocalVM.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: false)

        clearLocalVM.toggleHandsFreeLock()
        #expect(await waitUntil { clearLocalVM.state.isRecording })
        clearLocalVM.finishRecording()

        #expect(await waitUntil {
            if case .inserted(.onDeviceFallback) = clearLocalVM.state { return true }
            return false
        })
        #expect(clearLocalProxy.insertedTexts == ["Checking Clear Local fallback."])
        #expect(store.loadHistory().first?.model == "Clear Cleanup (Fallback)")
    }

    @Test("Keyboard language switch updates config, persists to App Group store, and cancels auto-start")
    func selectLanguagePersistsAndCancelsAutoStart() async {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var cfg = store.loadConfig()
        cfg.transcriptionEngine = .cohereNano
        cfg.provider = .applePrivateCloud
        cfg.language = "en"
        cfg.autoStartOnOpen = true
        store.saveConfig(cfg)

        let capture = MockAudioCapture()
        let vm = KeyboardViewModel(
            settingsStore: store,
            webCapture: capture,
            localTranscriber: { _, _ in "" },
            autoStartDelay: .milliseconds(60)
        )
        vm.bind(proxyProvider: { nil }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: false)
        vm.handleDidAppear()

        #expect(vm.activeLanguage == .english)

        // Switching to Spanish while auto-start is pending persists "es" and cancels auto-start.
        vm.selectLanguage(.spanish)
        #expect(vm.activeLanguage == .spanish)
        #expect(vm.config.language == "es")
        #expect(store.loadConfig().language == "es")

        try? await Task.sleep(for: .milliseconds(90))
        #expect(vm.state == .idle)
        #expect(capture.startCalls == 0)

        // Switching to Auto persists "auto".
        vm.selectLanguage(.auto)
        #expect(vm.activeLanguage == .auto)
        #expect(vm.config.language == "auto")
        #expect(store.loadConfig().language == "auto")

        // Switching back to English persists "en".
        vm.selectLanguage(.english)
        #expect(vm.activeLanguage == .english)
        #expect(vm.config.language == "en")
        #expect(store.loadConfig().language == "en")
    }

    @Test("Clear Local keyboard hides Auto, shows Spanish speech-only bypass without warmup blocking, and confirms Off+ES style switch")
    func clearLocalKeyboardLanguageBypassAndTransitions() {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var cfg = store.loadConfig()
        cfg.transcriptionEngine = .cohereNano
        cfg.provider = .localCleanup
        cfg.language = "en"
        cfg.style = .polishedEmail
        store.saveConfig(cfg)

        let vm = KeyboardViewModel(
            settingsStore: store,
            webCapture: MockAudioCapture(),
            localTranscriber: { _, _ in "" }
        )
        vm.bind(proxyProvider: { nil }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: false)

        // 1. Clear Local + English hides Auto and keeps cleanup active.
        #expect(vm.availableLanguages == [.english, .spanish])
        #expect(vm.activeLanguage == .english)
        #expect(vm.effectiveCleanupState == .active(.localCleanup))
        #expect(vm.isEffectiveCleanupActive == true)
        #expect(vm.isCleanupBypassedForLanguage == false)
        #expect(vm.config.needsLocalCleanupModel == true)

        // Simulate Clear Local warmup in progress: English blocks, Spanish does NOT wait for an English-only model.
        vm.updateWarmupSequencePhase(.cleanup(startedAt: Date(), followedSpeech: false))
        #expect(vm.isBlockingForWarmupSequence == true)
        #expect(vm.isBlockingForModelWarmup == true)

        // 2. Switching to Spanish enters Speech only bypass, posts brief notice, and immediately unblocks local cleanup warmup.
        vm.selectLanguage(.spanish)
        #expect(vm.activeLanguage == .spanish)
        #expect(vm.effectiveCleanupState == .bypassedForLanguage(.localCleanup, .spanish))
        #expect(vm.isEffectiveCleanupActive == false)
        #expect(vm.isCleanupBypassedForLanguage == true)
        #expect(vm.transientStatusNotice == "Spanish · Speech only")
        #expect(vm.config.needsLocalCleanupModel == false)
        #expect(vm.isBlockingForWarmupSequence == false)
        #expect(vm.isBlockingForModelWarmup == false)

        // Reset warmup phase for remaining transitions.
        vm.updateWarmupSequencePhase(.idle)

        // 3. Returning to English restores saved Polished style immediately and clears transient notice.
        vm.selectLanguage(.english)
        #expect(vm.activeLanguage == .english)
        #expect(vm.config.style == .polishedEmail)
        #expect(vm.effectiveCleanupState == .active(.localCleanup))
        #expect(vm.transientStatusNotice == nil)

        // 4. Bypass tray "Switch to English" restores English + Polished from Spanish.
        vm.selectLanguage(.spanish)
        #expect(vm.isCleanupBypassedForLanguage == true)
        vm.switchToEnglishAndResumeCleanup()
        #expect(vm.activeLanguage == .english)
        #expect(vm.effectiveCleanupState == .active(.localCleanup))
        #expect(vm.config.style == .polishedEmail)
        #expect(vm.transientStatusNotice == nil)

        // 5. Clear Local + Spanish -> Off restores all 3 languages, keeps Spanish, and requires English switch to enable a style.
        vm.selectLanguage(.spanish)
        vm.setCleanupEnabled(false)
        #expect(vm.config.provider == .off)
        #expect(vm.config.lastActiveProvider == .localCleanup)
        #expect(vm.activeLanguage == .spanish)
        #expect(vm.availableLanguages == [.auto, .english, .spanish])
        #expect(vm.effectiveCleanupState == .off)
        #expect(vm.requiresEnglishSwitchToEnableStyle == true)

        // Confirming "Switch to English" switches to EN, re-enables Clear Local, and applies the chosen style.
        vm.switchToEnglishAndSelectStyle(.conciseChat)
        #expect(vm.activeLanguage == .english)
        #expect(vm.config.provider == .localCleanup)
        #expect(vm.config.style == .conciseChat)
        #expect(vm.effectiveCleanupState == .active(.localCleanup))
        #expect(vm.requiresEnglishSwitchToEnableStyle == false)

        // 6. Auto -> Clear Local (re-enabling from Off + Auto) resolves visibly to EN and restores Auto when turned Off again,
        // unless the user explicitly taps EN afterward.
        vm.setCleanupEnabled(false)
        vm.selectLanguage(.auto)
        #expect(vm.activeLanguage == .auto)
        vm.setCleanupEnabled(true)
        #expect(vm.config.provider == .localCleanup)
        #expect(vm.activeLanguage == .english)
        #expect(vm.config.rememberedAutoLanguage == true)

        vm.setCleanupEnabled(false)
        #expect(vm.activeLanguage == .auto)
        #expect(vm.config.rememberedAutoLanguage == false)

        vm.setCleanupEnabled(true)
        #expect(vm.config.rememberedAutoLanguage == true)
        vm.selectLanguage(.english) // explicit selection clears remembered Auto
        #expect(vm.config.rememberedAutoLanguage == false)
        vm.setCleanupEnabled(false)
        #expect(vm.activeLanguage == .english)

        // 7. Off + Spanish with a Spanish-capable remembered provider enables normally without English-switch prompt.
        var cloudCfg = store.loadConfig()
        cloudCfg.provider = .applePrivateCloud
        cloudCfg.language = "es"
        cloudCfg.setCleanupEnabled(false)
        store.saveConfig(cloudCfg)
        vm.refreshEnvironment()
        #expect(vm.requiresEnglishSwitchToEnableStyle == false)
        vm.selectStyle(.naturalClean)
        #expect(vm.config.provider == .applePrivateCloud)
        #expect(vm.activeLanguage == .spanish)
        #expect(vm.effectiveCleanupState == .active(.applePrivateCloud))

        // 8. Missing Clear Speech puts keyboard into `.modelSetupRequired` setup state, blocking both
        //    toggles and dictation until Clear Speech is downloaded in Clear Dictation.
        var missingCohereCfg = store.loadConfig()
        missingCohereCfg.transcriptionEngine = .cohereNano
        missingCohereCfg.provider = .localCleanup
        missingCohereCfg.language = "es"
        store.saveConfig(missingCohereCfg)
        let missingCohereVM = KeyboardViewModel(
            settingsStore: store,
            webCapture: MockAudioCapture(),
            localTranscriber: { _, _ in "" },
            cohereModelInstalledChecker: { false }
        )
        missingCohereVM.bind(proxyProvider: { nil }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        missingCohereVM.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: false)
        #expect(missingCohereVM.setupIssue == .modelSetupRequired)
        #expect(missingCohereVM.state == .idle)

        missingCohereVM.toggleHandsFreeLock()
        if case .error(let msg) = missingCohereVM.state {
            #expect(msg.contains("downloading models"))
        } else {
            Issue.record("Expected missing Clear Speech warning on dictation attempt, got \(missingCohereVM.state)")
        }
    }

    @Test("Apple Speech hides Auto in KeyboardViewModel and clamps legacy Auto to English")
    func appleSpeechHidesAutoInKeyboardViewModel() {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var legacyApple = DictationConfig.default
        legacyApple.transcriptionEngine = .appleSpeech
        legacyApple.provider = .applePrivateCloud
        legacyApple.language = "auto"
        store.saveConfig(legacyApple)

        let kb = KeyboardViewModel(
            settingsStore: store,
            webCapture: MockAudioCapture(),
            localTranscriber: { _, _ in "" }
        )
        kb.bind(proxyProvider: { nil }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        kb.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: false)

        #expect(kb.availableLanguages == [.english, .spanish])
        #expect(kb.activeLanguage == .english)

        kb.selectLanguage(.spanish)
        #expect(kb.activeLanguage == .spanish)
        #expect(kb.availableLanguages == [.english, .spanish])

        kb.selectLanguage(.auto)
        #expect(kb.activeLanguage == .english)
        #expect(store.loadConfig().language == "en")
    }

    @Test("Cursor context captures surrounding text for normal fields and skips password/OTP/card fields")
    func cursorContextCapturesSurroundingTextAndSkipsSensitiveFields() {
        let proxy = MockTextProxy()
        proxy.documentContextBeforeInput = "Hey Alex, let's meet at "
        proxy.documentContextAfterInput = " tomorrow"

        let context = KeyboardViewModel.captureCursorContext(from: proxy)
        #expect(context?.beforeCursor == "Hey Alex, let's meet at ")
        #expect(context?.afterCursor == " tomorrow")

        // Password / secure fields must never expose surrounding text.
        proxy.isSecureTextEntry = true
        #expect(KeyboardViewModel.captureCursorContext(from: proxy) == nil)
        proxy.isSecureTextEntry = false

        for sensitiveType: UITextContentType in [.password, .newPassword, .oneTimeCode, .creditCardNumber] {
            proxy.textContentType = sensitiveType
            #expect(KeyboardViewModel.captureCursorContext(from: proxy) == nil)
        }

        // Regular non-sensitive content types still work cleanly.
        proxy.textContentType = .emailAddress
        #expect(KeyboardViewModel.captureCursorContext(from: proxy) != nil)

        // Empty / whitespace-only field returns nil.
        proxy.documentContextBeforeInput = "   "
        proxy.documentContextAfterInput = nil
        #expect(KeyboardViewModel.captureCursorContext(from: proxy) == nil)
    }

    @Test("Host returning active after resign-active restores direct insertion and records Full Access verification")
    func hostDidBecomeActiveRestoresVisibility() async throws {
        let suite = "test.cleardictation.hostactive.\(UUID().uuidString)"
        let store = DictationSettingsStore(suiteName: suite)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        var pccConfig = DictationConfig.default
        pccConfig.provider = .applePrivateCloud
        store.saveConfig(pccConfig)

        let capture = MockAudioCapture()
        let proxy = MockTextProxy()
        let vm = KeyboardViewModel(
            settingsStore: store,
            webCapture: capture,
            localTranscriber: { _, _ in "hello after permission alert" },
            privateCloudCleaner: { _, _ in "Hello after permission alert." },
            privateCloudPrewarmer: { _ in },
            privateCloudCacheClearer: {}
        )
        vm.bind(proxyProvider: { proxy }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        let hostView = UIView()
        vm.handleAppear(hostView: hostView, hasFullAccess: true, needsInputModeSwitchKey: false)
        #expect(store.hasVerifiedKeyboardFullAccess() == true)

        // Simulate `.NSExtensionHostWillResignActive` (e.g., mic alert or Control Center) followed
        // by `.NSExtensionHostDidBecomeActive` without `viewWillAppear` firing again.
        vm.handleDisappear()
        vm.handleHostDidBecomeActive(hostView: hostView, hasFullAccess: true, needsInputModeSwitchKey: false)

        vm.toggleHandsFreeLock()
        #expect(await waitUntil { vm.state.isRecording })
        vm.finishRecording()
        #expect(await waitUntil { vm.state == .inserted(.cleaned) })

        #expect(proxy.insertedTexts.joined() == "Hello after permission alert.")
        #expect(vm.heldDictation == nil)
    }

    @Test("StreamingInsertionSession handles NBSP/smart-quote reconciliation, secure field skip, fallback reset, and disappear rollback")
    func streamingSessionAndUndoHardening() {
        let proxy = MockTextProxy()
        let session = KeyboardViewModel.StreamingInsertionSession(documentIdentifier: proxy.documentIdentifier)

        // Secure fields must never receive live streaming partials.
        proxy.isSecureTextEntry = true
        session.applyPartial("secret", to: proxy)
        #expect(session.hasInserted == false)
        #expect(proxy.insertedTexts.isEmpty)

        // Regular field: stream partial, host normalizes apostrophe & NBSP, then resetForFallback rolls it back cleanly.
        proxy.isSecureTextEntry = false
        session.applyPartial("It's ready", to: proxy)
        #expect(session.hasInserted == true)
        proxy.documentContextBeforeInput = "It\u{2019}s\u{00A0}ready"
        session.resetForFallback(on: proxy)
        #expect(session.hasInserted == false)
        #expect(proxy.deletedCount == "It's ready".count)

        // After resetForFallback, finalize inserts the full fallback text cleanly.
        proxy.documentContextBeforeInput = ""
        let finalized = session.finalize(with: "It is completely ready.", on: proxy)
        #expect(finalized == "It is completely ready.")
        #expect(session.didFailDivergentReconciliation == false)

        // Mid-stream disappear rollback deletes partial while proxy is attached so HeldDictation never duplicates.
        let dismissProxy = MockTextProxy()
        let dismissSession = KeyboardViewModel.StreamingInsertionSession(documentIdentifier: dismissProxy.documentIdentifier)
        dismissSession.applyPartial("Let's meet", to: dismissProxy)
        dismissProxy.documentContextBeforeInput = "Let's meet"
        #expect(dismissSession.rollbackOnDisappear(on: dismissProxy) == true)
        #expect(dismissSession.hasInserted == false)
        #expect(dismissProxy.deletedCount == "Let's meet".count)
    }

    @Test("Formatted insertion respects Spanish opening punctuation and attaching punctuation; Undo clears on empty field")
    func formattedInsertionAndUndoEmptyField() async throws {
        #expect(KeyboardViewModel.formattedInsertion(for: "Cómo estás?", contextBeforeInput: "¿") == "Cómo estás?")
        #expect(KeyboardViewModel.formattedInsertion(for: "Listo!", contextBeforeInput: "¡") == "Listo!")
        #expect(KeyboardViewModel.formattedInsertion(for: ", thanks", contextBeforeInput: "Hello") == ", thanks")
        #expect(KeyboardViewModel.formattedInsertion(for: "world", contextBeforeInput: "Hello") == " world")

        let suite = "test.cleardictation.undo.\(UUID().uuidString)"
        let store = DictationSettingsStore(suiteName: suite)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        var pccConfig = DictationConfig.default
        pccConfig.provider = .applePrivateCloud
        store.saveConfig(pccConfig)

        let capture = MockAudioCapture()
        let proxy = MockTextProxy()
        let vm = KeyboardViewModel(
            settingsStore: store,
            webCapture: capture,
            localTranscriber: { _, _ in "hello world" },
            privateCloudCleaner: { _, _ in "Hello world." },
            privateCloudPrewarmer: { _ in },
            privateCloudCacheClearer: {}
        )
        vm.bind(proxyProvider: { proxy }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: false)

        vm.toggleHandsFreeLock()
        #expect(await waitUntil { vm.state.isRecording })
        vm.finishRecording()
        #expect(await waitUntil { vm.state == .inserted(.cleaned) })
        #expect(vm.canUndoLastDictation == true)

        // Host field becomes empty (`documentContextBeforeInput == nil`): Undo must clear immediately.
        proxy.documentContextBeforeInput = nil
        vm.handleTextDidChange()
        #expect(vm.canUndoLastDictation == false)
    }

    @Test("Style and language switches are ignored when Full Access is off or recording is active")
    func styleAndLanguageGuardedDuringRecordingAndNoFullAccess() async throws {
        let suite = "test.cleardictation.guard.\(UUID().uuidString)"
        let store = DictationSettingsStore(suiteName: suite)
        store.setSetupChoiceConfirmed(true)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let capture = MockAudioCapture()
        let vm = KeyboardViewModel(
            settingsStore: store,
            webCapture: capture,
            localTranscriber: { _, _ in "" },
            privateCloudPrewarmer: { _ in },
            privateCloudCacheClearer: {}
        )
        vm.bind(proxyProvider: { nil }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        vm.handleAppear(hostView: UIView(), hasFullAccess: false, needsInputModeSwitchKey: true)

        vm.selectStyle(.polishedEmail)
        vm.selectLanguage(.spanish)
        #expect(vm.config.style == .naturalClean)
        #expect(vm.activeLanguage == .english)

        // With Full Access on, switching during active recording is also blocked.
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)
        vm.toggleHandsFreeLock()
        #expect(await waitUntil { vm.state.isRecording })
        vm.selectStyle(.conciseChat)
        vm.selectLanguage(.spanish)
        #expect(vm.config.style == .naturalClean)
        #expect(vm.activeLanguage == .english)
        vm.cancelActiveOperation()
    }

    @Test("StreamingInsertionSession tolerates lagged XPC textDidChange snapshots and blocks late partials after resetForFallback")
    func streamingSessionLaggedEchoAndFallbackGate() {
        let proxy = MockTextProxy()
        let session = KeyboardViewModel.StreamingInsertionSession(documentIdentifier: proxy.documentIdentifier)

        session.applyPartial("Hello", to: proxy)
        session.applyPartial("Hello world", to: proxy)
        #expect(proxy.documentContextBeforeInput == "Hello world")

        // Lagged XPC textDidChange echoing Chunk 1 ("Hello") must still match active stream history.
        #expect(session.matchesActiveStreamContext(before: "Hello") == true)
        #expect(session.matchesActiveStreamContext(before: "Hello world") == true)
        // Genuine external edit to unrelated text still fails match.
        #expect(session.matchesActiveStreamContext(before: "Completely different field") == false)

        // Resetting for fallback must roll back streamed text AND reject any late timed-out partials.
        session.resetForFallback(on: proxy)
        #expect(proxy.documentContextBeforeInput == "")
        #expect(session.hasInserted == false)
        #expect(session.acceptsPartials == false)

        session.applyPartial("Late timed-out chunk", to: proxy)
        #expect(proxy.documentContextBeforeInput == "")
        #expect(session.hasInserted == false)

        // Final fallback text still inserts cleanly.
        let final = session.finalize(with: "Fallback transcript.", on: proxy)
        #expect(final == "Fallback transcript.")
        #expect(proxy.documentContextBeforeInput == "Fallback transcript.")
    }

    @Test("Retryable keyboard audio expires independently of persistent error message and clears immediately on disappear")
    func retryableAudioExpiresAndClearsOnDisappear() async throws {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var cfg = DictationConfig.default
        cfg.provider = .off
        cfg.transcriptionEngine = .cohereNano
        cfg.hapticsEnabled = false
        cfg.saveHistory = false
        cfg.autoStartOnOpen = false
        store.saveConfig(cfg)

        let capture = MockAudioCapture()
        let proxy = MockTextProxy()
        let vm = KeyboardViewModel(
            settingsStore: store,
            webCapture: capture,
            localTranscriber: { _, _ in
                throw CohereNanoRuntimeError.lowMemoryHeadroom
            },
            retryableAudioTTL: .milliseconds(80)
        )
        vm.bind(proxyProvider: { proxy }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: false)

        // 1. Trigger a retryable transcription error: audio stays briefly, then expires while error remains visible.
        vm.beginHoldToTalk()
        #expect(await waitUntil { vm.state.isActiveCapture && capture.startCalls == 1 })
        vm.finishRecording()
        #expect(await waitUntil {
            if case .error = vm.state { return true }
            return false
        })

        let firstWav = try #require(capture.lastWavURL)
        #expect(vm.canRetryLastCapture == true)
        #expect(FileManager.default.fileExists(atPath: firstWav.path) == true)

        // After TTL elapses, WAV file is deleted and Retry button disappears, while error stays readable.
        #expect(await waitUntil { vm.canRetryLastCapture == false })
        #expect(FileManager.default.fileExists(atPath: firstWav.path) == false)
        if case .error = vm.state {} else {
            Issue.record("Expected error message to remain readable after audio expiry, got \(String(describing: vm.state))")
        }

        // 2. Trigger another retryable error with a long TTL and verify handleDisappear deletes WAV immediately.
        let vm2 = KeyboardViewModel(
            settingsStore: store,
            webCapture: capture,
            localTranscriber: { _, _ in
                throw CohereNanoRuntimeError.lowMemoryHeadroom
            },
            retryableAudioTTL: .seconds(30)
        )
        vm2.bind(proxyProvider: { proxy }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        vm2.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: false)

        vm2.beginHoldToTalk()
        #expect(await waitUntil { vm2.state.isActiveCapture && capture.startCalls == 2 })
        vm2.finishRecording()
        #expect(await waitUntil {
            if case .error = vm2.state { return true }
            return false
        })

        let secondWav = try #require(capture.lastWavURL)
        #expect(vm2.canRetryLastCapture == true)
        #expect(FileManager.default.fileExists(atPath: secondWav.path) == true)

        vm2.handleDisappear()
        #expect(vm2.canRetryLastCapture == false)
        #expect(FileManager.default.fileExists(atPath: secondWav.path) == false)
        #expect(vm2.state == .idle)
    }

    @Test("KeyboardViewModel runs OpenAI Fast with local STT and classifies OpenAI errors cleanly")
    func keyboardOpenAIModeExecutionAndRetryClassification() async throws {
        let suite = "test.cleardictation.kb.openai.\(UUID().uuidString)"
        let store = DictationSettingsStore(suiteName: suite)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var cfg = DictationConfig.default
        cfg.provider = .openAIFast
        cfg.saveHistory = true
        store.saveConfig(cfg)

        let capture = MockAudioCapture()
        let proxy = MockTextProxy()
        let localCounter = OSAllocatedUnfairLock<Int>(initialState: 0)

        let vm = KeyboardViewModel(
            settingsStore: store,
            webCapture: capture,
            localTranscriber: { _, _ in
                localCounter.withLock { $0 += 1 }
                return "dinner at seven pm"
            },
            openAICleaner: { _, _ in
                (text: "Dinner at 7 PM.", cachedTokens: 1152)
            }
        )
        vm.bind(
            proxyProvider: { proxy },
            advanceInputMode: {},
            handleInputModeList: { _, _ in }
        )
        let host = UIView()
        vm.handleAppear(hostView: host, hasFullAccess: true, needsInputModeSwitchKey: true)

        vm.toggleHandsFreeLock()
        try await Task.sleep(for: .milliseconds(40))
        vm.finishRecording()

        for _ in 0..<40 {
            if case .inserted = vm.state { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        #expect(localCounter.withLock { $0 } == 1)
        #expect(proxy.documentContextBeforeInput == "Dinner at 7 PM.")
        let history = store.loadHistory()
        #expect(history.count == 1)
        #expect(history.first?.provider == .openAIFast)
        #expect(history.first?.model == "OpenAI Fast (gpt-6.2-sol)")
        #expect(history.first?.transcriptionEngine == .cohereNano)
        #expect(history.first?.cachedInputTokens == 1152)

        // Missing OpenAI key blocks manual dictation start with a clear Settings prompt.
        let blockedVM = KeyboardViewModel(
            settingsStore: store,
            webCapture: MockAudioCapture(),
            localTranscriber: { _, _ in "dinner at seven pm" },
            openAIKeyChecker: { false }
        )
        blockedVM.bind(proxyProvider: { proxy }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        blockedVM.handleAppear(hostView: host, hasFullAccess: true, needsInputModeSwitchKey: true)
        blockedVM.toggleHandsFreeLock()
        if case .error(let msg) = blockedVM.state {
            #expect(msg.contains("OpenAI key"))
        } else {
            Issue.record("Expected missing OpenAI key error, got \(blockedVM.state)")
        }
        blockedVM.teardown()

        // Configuration error (missing API key) is non-retryable and clears retryable audio.
        let missingKeyCapture = MockAudioCapture()
        let missingKeyVM = KeyboardViewModel(
            settingsStore: store,
            webCapture: missingKeyCapture,
            localTranscriber: { _, _ in "dinner at seven pm" },
            openAICleaner: { _, _ in throw OpenAIClientError.missingAPIKey }
        )
        missingKeyVM.bind(proxyProvider: { proxy }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        missingKeyVM.handleAppear(hostView: host, hasFullAccess: true, needsInputModeSwitchKey: true)
        missingKeyVM.toggleHandsFreeLock()
        try await Task.sleep(for: .milliseconds(40))
        missingKeyVM.finishRecording()
        for _ in 0..<40 {
            if case .error = missingKeyVM.state { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        if case .error(let msg) = missingKeyVM.state {
            #expect(msg.contains("OpenAI API key"))
        } else {
            Issue.record("Expected missing OpenAI API key error, got \(missingKeyVM.state)")
        }
        #expect(missingKeyVM.canRetryLastCapture == false)
        missingKeyVM.teardown()

        // Transient timeout on OpenAI Fast falls back cleanly to raw local transcript insertion.
        let fallbackProxy = MockTextProxy()
        let timeoutVM = KeyboardViewModel(
            settingsStore: store,
            webCapture: MockAudioCapture(),
            localTranscriber: { _, _ in "dinner at seven pm" },
            openAICleaner: { _, _ in throw OpenAIClientError.timedOut }
        )
        timeoutVM.bind(proxyProvider: { fallbackProxy }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        timeoutVM.handleAppear(hostView: host, hasFullAccess: true, needsInputModeSwitchKey: true)
        timeoutVM.toggleHandsFreeLock()
        try await Task.sleep(for: .milliseconds(40))
        timeoutVM.finishRecording()
        for _ in 0..<40 {
            if case .inserted = timeoutVM.state { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(timeoutVM.state == .inserted(.rawFallback))
        #expect(fallbackProxy.documentContextBeforeInput == "dinner at seven pm")
        timeoutVM.teardown()
    }

    @Test("KeyboardViewModel delays warm-load hint to avoid flicker, promotes slow loads, and clears immediately when ready")
    func keyboardWarmupHintLifecycle() async throws {
        let suite = "test.cleardictation.kb.warmup.\(UUID().uuidString)"
        let store = DictationSettingsStore(suiteName: suite)
        store.setSetupChoiceConfirmed(true)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let vm = KeyboardViewModel(
            settingsStore: store,
            webCapture: MockAudioCapture(),
            localTranscriber: { _, _ in "ok" },
            idleWarmupHintDelay: .milliseconds(120)
        )
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)

        // Fast warm load that finishes before the delay never flashes or gates.
        let fastStart = Date()
        vm.updateSpeechModelWarmupState(isLoading: true, startedAt: fastStart, isColdCompile: false)
        #expect(vm.speechModelWarmupStartedAt == fastStart)
        #expect(vm.showIdleWarmupHint == false)
        #expect(vm.isBlockingForSpeechModelWarmup == false)
        vm.updateSpeechModelWarmupState(isLoading: false, startedAt: nil)
        try await Task.sleep(for: .milliseconds(180))
        #expect(vm.speechModelWarmupStartedAt == nil)
        #expect(vm.showIdleWarmupHint == false)

        // Unexpectedly slow presumed-warm load (>= delay) promotes to gating and clears immediately once ready.
        let slowStart = Date()
        vm.updateSpeechModelWarmupState(isLoading: true, startedAt: slowStart, isColdCompile: false)
        #expect(vm.showIdleWarmupHint == false)
        for _ in 0..<80 {
            if vm.showIdleWarmupHint { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(vm.speechModelWarmupStartedAt == slowStart)
        #expect(vm.showIdleWarmupHint == true)
        #expect(vm.isBlockingForSpeechModelWarmup == true)

        vm.updateSpeechModelWarmupState(isLoading: false, startedAt: nil)
        #expect(vm.speechModelWarmupStartedAt == nil)
        #expect(vm.showIdleWarmupHint == false)
        #expect(vm.isBlockingForSpeechModelWarmup == false)
    }

    @Test("Cold speech model compile gates recording and auto-start immediately, then stays ready at Dictate")
    func coldWarmupGatesRecordingAndAutoStartThenStaysIdle() async throws {
        let suite = "test.cleardictation.kb.coldgate.\(UUID().uuidString)"
        let store = DictationSettingsStore(suiteName: suite)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var cfg = DictationConfig.default
        cfg.transcriptionEngine = .cohereNano
        cfg.provider = .applePrivateCloud
        cfg.autoStartOnOpen = true
        store.saveConfig(cfg)

        let capture = MockAudioCapture()
        let proxy = MockTextProxy()
        let vm = KeyboardViewModel(
            settingsStore: store,
            webCapture: capture,
            localTranscriber: { _, _ in "ok" },
            privateCloudPrewarmer: { _ in },
            idleWarmupHintDelay: .seconds(10)
        )
        vm.bind(proxyProvider: { proxy }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)

        // Cold compile blocks from frame 1 (ignoring the 10 s warm-load delay).
        let coldStart = Date()
        vm.updateSpeechModelWarmupState(isLoading: true, startedAt: coldStart, isColdCompile: true)
        #expect(vm.isBlockingForSpeechModelWarmup == true)

        // Auto-start and manual recording triggers are gated while optimizing.
        vm.handleDidAppear()
        try await Task.sleep(for: .milliseconds(60))
        #expect(vm.state == .idle)

        vm.beginHoldToTalk()
        #expect(vm.state == .idle)
        vm.toggleHandsFreeLock()
        #expect(vm.state == .idle)

        // Finishing cold optimization unlocks the stage, stays ready at Dictate (no surprise recording),
        // and triggers deferred WKWebView capture prewarm now that peak compiler RAM has cleared.
        let prewarmsBeforeFinish = capture.prewarmCalls
        vm.updateSpeechModelWarmupState(isLoading: false, startedAt: nil)
        try await Task.sleep(for: .milliseconds(60))
        #expect(vm.isBlockingForSpeechModelWarmup == false)
        #expect(vm.state == .idle)
        #expect(capture.prewarmCalls == prewarmsBeforeFinish + 1)

        // Manual recording works immediately once unlocked.
        vm.toggleHandsFreeLock()
        #expect(await waitUntil { vm.state.isRecording })
        vm.cancelActiveOperation()

        // Routine warm reload never blocks auto-start or active recording.
        vm.handleDisappear()
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)
        vm.updateSpeechModelWarmupState(isLoading: true, startedAt: Date(), isColdCompile: false)
        #expect(vm.isBlockingForSpeechModelWarmup == false)
        vm.handleDidAppear()
        #expect(await waitUntil { vm.state.isRecording })
        #expect(vm.isBlockingForSpeechModelWarmup == false)
        vm.cancelActiveOperation()
        vm.teardown()
    }

    @Test("Apple Speech mode never gates on Cohere Nano warm-up")
    func nonCohereModesNeverGateOnWarmup() {
        let cases: [(TranscriptionEngine, CleanupProvider)] = [
            (.appleSpeech, .applePrivateCloud),
            (.appleSpeech, .openAIFast),
        ]

        for (engine, provider) in cases {
            let suite = "test.cleardictation.kb.noncohere.\(UUID().uuidString)"
            let store = DictationSettingsStore(suiteName: suite)
            defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

            var cfg = DictationConfig.default
            cfg.transcriptionEngine = engine
            cfg.provider = provider
            store.saveConfig(cfg)

            let vm = KeyboardViewModel(
                settingsStore: store,
                webCapture: MockAudioCapture(),
                localTranscriber: { _, _ in "ok" }
            )
            vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)
            vm.updateSpeechModelWarmupState(isLoading: true, startedAt: Date(), isColdCompile: true)
            #expect(vm.isBlockingForSpeechModelWarmup == false)
            #expect(vm.isBlockingForModelWarmup == false)
            vm.updateWarmupSequencePhase(.speech(startedAt: Date(), includesCleanup: false))
            #expect(vm.isBlockingForModelWarmup == false)
            vm.updateWarmupSequencePhase(.idle)
            vm.teardown()
        }
    }

    @Test("Disappearing while idle resets AudioContext, and digital-zero silence reports mic silence instead of No speech detected")
    func idleDisappearResetsAudioContextAndDistinguishesDigitalSilence() async {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let capture = MockAudioCapture()
        let proxy = MockTextProxy()
        let vm = KeyboardViewModel(
            settingsStore: store,
            webCapture: capture,
            localTranscriber: { _, _ in "" },
            privateCloudPrewarmer: { _ in }
        )
        vm.bind(proxyProvider: { proxy }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: false)

        // 1. Disappearing while idle closes any suspended AudioContext so backgrounding doesn't leave a stale graph.
        vm.handleDisappear()
        #expect(capture.resetAudioContextCalls == 1)

        // Reappear for capture tests.
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: false)

        // 2. Digital-zero capture (maxPeak == 0) reports a microphone silence error rather than "No speech detected".
        capture.stopSampleAmplitude = 0
        capture.stopMaxPeak = 0
        vm.toggleHandsFreeLock()
        #expect(await waitUntil { vm.state.isRecording })
        vm.finishRecording()
        #expect(await waitUntil {
            if case .error("No speech detected") = vm.state { return true }
            return false
        })

        // 3. Real room noise below audible speech threshold (maxPeak > 0) still reports "No speech detected".
        capture.stopSampleAmplitude = 20 // ~0.0006 peak (non-zero noise floor, below speech gate)
        capture.stopMaxPeak = 0.0006
        vm.toggleHandsFreeLock()
        #expect(await waitUntil { vm.state.isRecording })
        vm.finishRecording()
        #expect(await waitUntil {
            if case .error("No speech detected") = vm.state { return true }
            return false
        })
        vm.teardown()
    }

    @Test("Keyboard tray Off remembers active provider, selecting any style restores cleanup, and cancels auto-start")
    func keyboardCleanupOffAndStyleSelectionBehavior() async {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var cfg = store.loadConfig()
        cfg.provider = .openAIFast
        cfg.style = .polishedEmail
        cfg.autoStartOnOpen = true
        store.saveConfig(cfg)

        final class ClearCounter: @unchecked Sendable {
            var clears = 0
        }
        let clearCounter = ClearCounter()
        let capture = MockAudioCapture()
        let vm = KeyboardViewModel(
            settingsStore: store,
            webCapture: capture,
            localTranscriber: { _, _ in "quick reply" },
            privateCloudPrewarmer: { _ in },
            privateCloudCacheClearer: { clearCounter.clears += 1 },
            openAIKeyChecker: { true },
            autoStartDelay: .milliseconds(80)
        )
        vm.bind(proxyProvider: { nil }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)
        vm.handleDidAppear()

        // Selecting Off turns cleanup off, persists .off, preserves .openAIFast, and cancels auto-start.
        vm.setCleanupEnabled(false)
        #expect(vm.isCleanupEnabled == false)
        #expect(vm.config.provider == .off)
        #expect(vm.config.lastActiveProvider == .openAIFast)
        #expect(store.loadConfig().provider == .off)
        #expect(store.loadConfig().lastActiveProvider == .openAIFast)

        try? await Task.sleep(for: .milliseconds(120))
        #expect(vm.state == .idle)

        // Re-selecting the SAME style while Off restores the remembered provider (no early-return no-op).
        vm.selectStyle(.polishedEmail)
        #expect(vm.isCleanupEnabled == true)
        #expect(vm.config.provider == .openAIFast)
        #expect(vm.config.style == .polishedEmail)
        #expect(store.loadConfig().provider == .openAIFast)
        #expect(store.loadConfig().style == .polishedEmail)

        // Turning Off again and picking a DIFFERENT style atomically restores cleanup and updates style.
        vm.setCleanupEnabled(false)
        #expect(vm.isCleanupEnabled == false)
        vm.selectStyle(.conciseChat)
        #expect(vm.isCleanupEnabled == true)
        #expect(vm.config.provider == .openAIFast)
        #expect(vm.config.style == .conciseChat)
        #expect(store.loadConfig().provider == .openAIFast)
        #expect(store.loadConfig().style == .conciseChat)

        // Opening the style tray cancels any pending auto-start before capture begins.
        vm.handleDisappear()
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)
        vm.handleDidAppear()
        vm.cancelPendingAutoStart()
        try? await Task.sleep(for: .milliseconds(120))
        #expect(vm.state == .idle)

        // Switching Off from Apple Private Cloud clears any cached PCC session.
        var pccCfg = store.loadConfig()
        pccCfg.provider = .applePrivateCloud
        store.saveConfig(pccCfg)
        vm.refreshEnvironment()
        let clearsBefore = clearCounter.clears
        vm.setCleanupEnabled(false)
        #expect(vm.config.provider == .off)
        #expect(vm.config.lastActiveProvider == .applePrivateCloud)
        #expect(clearCounter.clears == clearsBefore + 1)
    }

    @Test("Keyboard cleanup guards Full Access, recording, missing OpenAI key on restore/style, and uninstalled Cohere Nano")
    func keyboardCleanupToggleGuardsAndEdgeCases() async {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var cfg = store.loadConfig()
        cfg.provider = .openAIFast
        cfg.style = .polishedEmail
        cfg.transcriptionEngine = .cohereNano
        store.saveConfig(cfg)

        final class Flags: @unchecked Sendable {
            var hasOpenAIKey = true
            var isCohereInstalled = true
        }
        let flags = Flags()
        var warmedEngines: [TranscriptionEngine] = []
        let capture = MockAudioCapture()
        let vm = KeyboardViewModel(
            settingsStore: store,
            webCapture: capture,
            localTranscriber: { _, _ in "hello" },
            privateCloudPrewarmer: { _ in },
            privateCloudCacheClearer: {},
            openAIKeyChecker: { flags.hasOpenAIKey },
            cohereModelInstalledChecker: { flags.isCohereInstalled },
            localSTTWarmupHandler: { engine in warmedEngines.append(engine) }
        )
        vm.bind(proxyProvider: { nil }, advanceInputMode: {}, handleInputModeList: { _, _ in })

        // Blocked without Full Access.
        vm.handleAppear(hostView: UIView(), hasFullAccess: false, needsInputModeSwitchKey: true)
        vm.setCleanupEnabled(false)
        #expect(vm.config.provider == .openAIFast)

        // Appearing with Full Access warms local STT (.cohereNano).
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)
        #expect(warmedEngines == [.cohereNano])

        // Turning cleanup Off preserves lastActiveProvider.
        vm.setCleanupEnabled(false)
        #expect(vm.config.provider == .off)
        #expect(vm.config.lastActiveProvider == .openAIFast)

        // Blocked during active recording.
        vm.toggleHandsFreeLock()
        #expect(await waitUntil { vm.state.isRecording })
        vm.setCleanupEnabled(true)
        #expect(vm.config.provider == .off)
        vm.cancelActiveOperation()

        // Selecting a style while Off when OpenAI key is missing fails early, stays Off, and preserves prior style.
        flags.hasOpenAIKey = false
        vm.selectStyle(.naturalClean)
        #expect(vm.config.provider == .off)
        #expect(vm.config.style == .polishedEmail)
        if case .error(let msg) = vm.state {
            #expect(msg.contains("OpenAI key"))
        } else {
            Issue.record("Expected missing OpenAI API key error on selectStyle, got \(vm.state)")
        }
        vm.dismissError()

        // Restoring via selectStyle once key exists succeeds cleanly and updates style.
        flags.hasOpenAIKey = true
        vm.selectStyle(.naturalClean)
        #expect(vm.config.provider == .openAIFast)
        #expect(vm.config.style == .naturalClean)

        // Uninstalled Clear Speech blocks starting a doomed recording.
        flags.isCohereInstalled = false
        vm.toggleHandsFreeLock()
        #expect(vm.state.isRecording == false)
        #expect(vm.setupIssue == .modelSetupRequired)
        if case .error(let msg) = vm.state {
            #expect(msg.contains("downloading models"))
        } else {
            Issue.record("Expected missing Clear Speech error before recording, got \(vm.state)")
        }
    }

    @Test("Auto-start on keyboard open enforces OpenAI key and Cohere Nano readiness checks before capture")
    func autoStartRespectsReadinessChecks() async {
        // 1. Missing OpenAI API key blocks auto-start.
        do {
            let (store, suite) = makeIsolatedStore()
            defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

            var cfg = store.loadConfig()
            cfg.provider = .openAIFast
            cfg.autoStartOnOpen = true
            store.saveConfig(cfg)

            let capture = MockAudioCapture()
            let vm = KeyboardViewModel(
                settingsStore: store,
                webCapture: capture,
                localTranscriber: { _, _ in "ok" },
                openAIKeyChecker: { false },
                autoStartDelay: .milliseconds(20)
            )
            vm.bind(proxyProvider: { nil }, advanceInputMode: {}, handleInputModeList: { _, _ in })
            vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)
            vm.handleDidAppear()

            #expect(await waitUntil {
                if case .error(let msg) = vm.state { return msg.contains("OpenAI key") }
                return false
            })
            #expect(vm.state.isRecording == false)
            #expect(capture.startCalls == 0)
            vm.teardown()
        }

        // 2. Uninstalled Clear Speech calmly gates keyboard (`setupIssue == .modelSetupRequired`) and blocks auto-start.
        do {
            let (store, suite) = makeIsolatedStore()
            defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

            var cfg = store.loadConfig()
            cfg.provider = .off
            cfg.transcriptionEngine = .cohereNano
            cfg.autoStartOnOpen = true
            store.saveConfig(cfg)

            let capture = MockAudioCapture()
            let vm = KeyboardViewModel(
                settingsStore: store,
                webCapture: capture,
                cohereModelInstalledChecker: { false },
                autoStartDelay: .milliseconds(20)
            )
            vm.bind(proxyProvider: { nil }, advanceInputMode: {}, handleInputModeList: { _, _ in })
            vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)
            vm.handleDidAppear()
            try? await Task.sleep(for: .milliseconds(50))

            #expect(vm.setupIssue == .modelSetupRequired)
            #expect(vm.state.isRecording == false)
            #expect(capture.startCalls == 0)
            vm.teardown()
        }

        // 3. Uninstalled Clear Speech also calmly gates and blocks auto-start when OpenAI Fast has a valid key.
        do {
            let (store, suite) = makeIsolatedStore()
            defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

            var cfg = store.loadConfig()
            cfg.provider = .openAIFast
            cfg.transcriptionEngine = .cohereNano
            cfg.autoStartOnOpen = true
            store.saveConfig(cfg)

            let capture = MockAudioCapture()
            let vm = KeyboardViewModel(
                settingsStore: store,
                webCapture: capture,
                openAIKeyChecker: { true },
                cohereModelInstalledChecker: { false },
                autoStartDelay: .milliseconds(20)
            )
            vm.bind(proxyProvider: { nil }, advanceInputMode: {}, handleInputModeList: { _, _ in })
            vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)
            vm.handleDidAppear()
            try? await Task.sleep(for: .milliseconds(50))

            #expect(vm.setupIssue == .modelSetupRequired)
            #expect(vm.state.isRecording == false)
            #expect(capture.startCalls == 0)
            vm.teardown()
        }
    }

    @Test("SpacebarTrackpadStepper maps slow drags at 1x precision, accelerates fast scrubs, and reverses with zero dead zone")
    func spacebarTrackpadStepperBehavior() {
        var stepper = SpacebarTrackpadStepper()

        // Slow precision drag: 9 pt per character.
        #expect(stepper.consume(deltaX: 4.5, deltaTime: 0.05) == 0)
        #expect(stepper.consume(deltaX: 4.5, deltaTime: 0.05) == 1)
        #expect(stepper.consume(deltaX: 18.0, deltaTime: 0.1) == 2)

        // Sub-character remainder carries forward until direction reverses, which resets immediately.
        #expect(stepper.consume(deltaX: 8.0, deltaTime: 0.1) == 0)
        #expect(stepper.consume(deltaX: -9.0, deltaTime: 0.1) == -1)

        // Fast horizontal scrub (> 650 pt/s) applies max velocity multiplier (~2.2x -> ~4.09 pt/char).
        stepper.reset()
        let fastSteps = stepper.consume(deltaX: 25.0, deltaTime: 0.016)
        #expect(fastSteps >= 5 && fastSteps <= 7)

        // Non-finite or zero deltas are ignored safely.
        #expect(stepper.consume(deltaX: 0, deltaTime: 0.016) == 0)
        #expect(stepper.consume(deltaX: .nan, deltaTime: 0.016) == 0)
        #expect(stepper.consume(deltaX: .infinity, deltaTime: 0.016) == 0)
    }

    @Test("Spacebar trackpad mode moves cursor via textDocumentProxy, cancels auto-start, clears Undo, and resets cleanly")
    func spacebarTrackpadCursorLifecycle() async {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var cfg = store.loadConfig()
        cfg.hapticsEnabled = false
        cfg.saveHistory = false
        cfg.autoStartOnOpen = false
        store.saveConfig(cfg)

        let capture = MockAudioCapture()
        let proxy = MockTextProxy()
        let vm = KeyboardViewModel(
            settingsStore: store,
            webCapture: capture,
            localTranscriber: { _, _ in "hello world" },
            privateCloudCleaner: { _, _ in "Hello world." },
            privateCloudPrewarmer: { _ in }
        )
        vm.bind(proxyProvider: { proxy }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)

        // Insert a dictation so Undo becomes available.
        vm.toggleHandsFreeLock()
        #expect(await waitUntil { vm.state.isRecording })
        vm.finishRecording()
        #expect(await waitUntil { proxy.insertedTexts == ["Hello world."] })
        #expect(vm.canUndoLastDictation == true)

        // Engaging trackpad mode clears Undo (cursor is moving away) and forwards offsets cleanly.
        vm.beginTrackpadCursorMode()
        #expect(vm.isTrackpadActive == true)
        #expect(vm.canUndoLastDictation == false)

        vm.moveCursor(byCharacterOffset: -3)
        vm.moveCursor(byCharacterOffset: 1)
        vm.moveCursor(byCharacterOffset: 0)
        #expect(proxy.adjustedOffsets == [-3, 1])

        // Keyboard disappearing cleanly exits trackpad mode so state never sticks.
        vm.handleDisappear()
        #expect(vm.isTrackpadActive == false)

        // Trackpad mode cannot activate while actively recording.
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)
        vm.toggleHandsFreeLock()
        #expect(await waitUntil { vm.state.isRecording })
        vm.beginTrackpadCursorMode()
        #expect(vm.isTrackpadActive == false)
        vm.cancelActiveOperation()
        vm.teardown()
    }

    @Test("Model warmup presentation tracks single-stage and chained two-stage Twin Dials state cleanly")
    func modelWarmupPresentationTracksStages() {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var cfg = store.loadConfig()
        cfg.provider = .localCleanup
        cfg.transcriptionEngine = .cohereNano
        cfg.hapticsEnabled = false
        store.saveConfig(cfg)

        let vm = KeyboardViewModel(
            settingsStore: store,
            webCapture: MockAudioCapture(),
            localTranscriber: { _, _ in "" }
        )
        vm.bind(proxyProvider: { nil }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)

        // Idle -> no warmup presentation.
        #expect(vm.activeModelWarmupPresentation == nil)

        // 1-stage Speech cold warmup.
        let t1 = Date().addingTimeInterval(-3)
        vm.updateSpeechModelWarmupState(isLoading: true, startedAt: t1, isColdCompile: true)
        let speechStage = vm.activeModelWarmupPresentation
        #expect(speechStage?.activeStage == .speech)
        #expect(speechStage?.speechCompletedInSequence == false)
        #expect(speechStage?.activeStartedAt == t1)
        #expect(speechStage?.topBarText == "Setup")

        // Chained Clear Local warmup after Speech -> 2 of 2 with Speech checked off.
        vm.updateSpeechModelWarmupState(isLoading: false, startedAt: nil, isColdCompile: false)
        let t2 = Date().addingTimeInterval(-2)
        vm.updateLocalCleanupWarmupState(.init(isLoading: true, startedAt: t2, followedSpeechWarmup: true))
        let chainedCleanup = vm.activeModelWarmupPresentation
        #expect(chainedCleanup?.activeStage == .cleanup)
        #expect(chainedCleanup?.includesBothStages == true)
        #expect(chainedCleanup?.speechCompletedInSequence == true)
        #expect(chainedCleanup?.topBarText == "Setup · 2 of 2")

        // Completion clears presentation cleanly.
        vm.updateLocalCleanupWarmupState(.idle)
        #expect(vm.activeModelWarmupPresentation == nil)

        // Standalone Clear Local warmup -> single stage without 2-of-2 prefix.
        vm.updateLocalCleanupWarmupState(.init(isLoading: true, startedAt: t2, followedSpeechWarmup: false))
        let standaloneCleanup = vm.activeModelWarmupPresentation
        #expect(standaloneCleanup?.activeStage == .cleanup)
        #expect(standaloneCleanup?.includesBothStages == false)
        #expect(standaloneCleanup?.speechCompletedInSequence == false)
        #expect(standaloneCleanup?.topBarText == "Setup")

        vm.updateLocalCleanupWarmupState(.idle)
        vm.teardown()
    }

    @Test("Unified Twin Dials warmup sequence shows Stage 1 -> Stage 2 -> both checked off -> Ready without re-triggering slow warmup")
    func unifiedTwinDialsSequenceLifecycleAndNoSecondPopup() async {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var cfg = store.loadConfig()
        cfg.provider = .localCleanup
        cfg.transcriptionEngine = .cohereNano
        cfg.hapticsEnabled = false
        store.saveConfig(cfg)

        let capture = MockAudioCapture()
        var postWarmupEngines: [TranscriptionEngine] = []
        let vm = KeyboardViewModel(
            settingsStore: store,
            webCapture: capture,
            localTranscriber: { _, _ in "" },
            localSTTWarmupHandler: { engine in postWarmupEngines.append(engine) },
            idleWarmupHintDelay: .milliseconds(30)
        )
        vm.bind(proxyProvider: { nil }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)
        postWarmupEngines.removeAll()

        // Stage 1: Cohere Nano active, Clear Local waiting ("Up next"), connector dim.
        let t1 = Date()
        vm.updateWarmupSequencePhase(.speech(startedAt: t1, includesCleanup: true))
        let stage1 = vm.activeModelWarmupPresentation
        #expect(stage1?.activeStage == .speech)
        #expect(stage1?.includesBothStages == true)
        #expect(stage1?.speechDialStatus == .active)
        #expect(stage1?.cleanupDialStatus == .waiting)
        #expect(stage1?.connectorFilled == false)
        #expect(stage1?.isCompleted == false)
        #expect(stage1?.topBarText == "Setup · 1 of 2")

        // Stage 2: seamless handoff — Cohere Nano stays checked off, connector fills, Clear Local sweeps.
        let t2 = Date()
        vm.updateWarmupSequencePhase(.cleanup(startedAt: t2, followedSpeech: true))
        let stage2 = vm.activeModelWarmupPresentation
        #expect(stage2?.activeStage == .cleanup)
        #expect(stage2?.includesBothStages == true)
        #expect(stage2?.speechDialStatus == .done)
        #expect(stage2?.cleanupDialStatus == .active)
        #expect(stage2?.connectorFilled == true)
        #expect(stage2?.isCompleted == false)
        #expect(stage2?.topBarText == "Setup · 2 of 2")

        // Completion beat: BOTH dials checked off ("Ready") with bright connector before Dictate appears.
        let t3 = Date()
        vm.updateWarmupSequencePhase(.completed(includesBothStages: true, finalStage: .cleanup, completedAt: t3))
        let doneBeat = vm.activeModelWarmupPresentation
        #expect(doneBeat?.includesBothStages == true)
        #expect(doneBeat?.speechDialStatus == .done)
        #expect(doneBeat?.cleanupDialStatus == .done)
        #expect(doneBeat?.connectorFilled == true)
        #expect(doneBeat?.isCompleted == true)
        #expect(doneBeat?.topBarText == "Setup · 2 of 2")

        // Transition to idle reveals Dictate and triggers silent Cohere Nano warm reload.
        vm.updateWarmupSequencePhase(.idle)
        #expect(vm.activeModelWarmupPresentation == nil)
        #expect(vm.isBlockingForModelWarmup == false)
        #expect(postWarmupEngines == [.cohereNano])

        // Post-sequence routine warm reload exceeding idleWarmupHintDelay must NEVER pop up "One-time setup" again.
        vm.updateSpeechModelWarmupState(isLoading: true, startedAt: Date(), isColdCompile: false)
        try? await Task.sleep(for: .milliseconds(80))
        #expect(vm.isSlowWarmupDetected == false)
        #expect(vm.isBlockingForModelWarmup == false)
        #expect(vm.activeModelWarmupPresentation == nil)

        vm.updateSpeechModelWarmupState(isLoading: false, startedAt: nil, isColdCompile: false)
        vm.teardown()
    }

    @Test("Recording start triggers non-blocking warm Clear Local prewarm on onLive only for active English Clear Local")
    func recordingStartTriggersWarmClearLocalPrewarmOnLiveOnlyWhenNeeded() async {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var cfg = store.loadConfig()
        cfg.provider = .localCleanup
        cfg.transcriptionEngine = .cohereNano
        cfg.language = "en"
        cfg.hapticsEnabled = false
        store.saveConfig(cfg)

        let capture = MockAudioCapture()
        var warmPrewarmCalls = 0
        let vm = KeyboardViewModel(
            settingsStore: store,
            webCapture: capture,
            localTranscriber: { _, _ in "hello" },
            localCleanupCleaner: { text, _ in text },
            cohereModelInstalledChecker: { true },
            localSTTWarmupHandler: { _ in },
            localCleanupWarmPrewarmer: { warmPrewarmCalls += 1 }
        )
        vm.bind(proxyProvider: { nil }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)

        // Appear alone must not fire recording-time warm prewarm.
        #expect(warmPrewarmCalls == 0)

        // Starting recording transitions to live and triggers warm Clear Local prewarm once.
        vm.toggleHandsFreeLock()
        try? await Task.sleep(for: .milliseconds(40))
        #expect(warmPrewarmCalls == 1)
        vm.cancelActiveOperation()

        // Switching to Spanish bypasses Clear Local -> recording must NOT prewarm Clear Local.
        vm.selectLanguage(.spanish)
        #expect(vm.config.needsLocalCleanupModel == false)
        vm.toggleHandsFreeLock()
        try? await Task.sleep(for: .milliseconds(40))
        #expect(warmPrewarmCalls == 1)
        vm.cancelActiveOperation()

        // Switching to Apple Private Cloud -> recording must NOT prewarm Clear Local.
        cfg.provider = .applePrivateCloud
        cfg.language = "en"
        store.saveConfig(cfg)
        vm.refreshEnvironment()
        vm.toggleHandsFreeLock()
        try? await Task.sleep(for: .milliseconds(40))
        #expect(warmPrewarmCalls == 1)
        vm.cancelActiveOperation()
        vm.teardown()
    }

    @Test("Model warmup gates style, cleanup toggle, and hands-free lock; aborted sequence does not suppress future slow-load hint")
    func warmupBlocksControlsAndAbortedSequenceDoesNotSuppressHint() async {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var cfg = store.loadConfig()
        cfg.provider = .localCleanup
        cfg.transcriptionEngine = .cohereNano
        cfg.style = .naturalClean
        cfg.hapticsEnabled = false
        store.saveConfig(cfg)

        let capture = MockAudioCapture()
        var postWarmupEngines: [TranscriptionEngine] = []
        let vm = KeyboardViewModel(
            settingsStore: store,
            webCapture: capture,
            localTranscriber: { _, _ in "ok" },
            localSTTWarmupHandler: { postWarmupEngines.append($0) },
            idleWarmupHintDelay: .milliseconds(30)
        )
        vm.bind(proxyProvider: { nil }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)
        postWarmupEngines.removeAll()

        // During Stage 2 Clear Local warmup, hands-free lock, cleanup toggle, and style changes are all blocked.
        vm.updateWarmupSequencePhase(.cleanup(startedAt: Date(), followedSpeech: true))
        #expect(vm.isBlockingForModelWarmup == true)
        vm.toggleHandsFreeLock()
        #expect(vm.state == .idle)
        vm.setCleanupEnabled(false)
        #expect(vm.config.provider == .localCleanup)
        vm.selectStyle(.polishedEmail)
        #expect(vm.config.style == .naturalClean)

        // Aborting directly to .idle (without .completed) must NOT run post-warmup reload or suppress slow hints.
        vm.updateWarmupSequencePhase(.idle)
        #expect(postWarmupEngines.isEmpty)
        #expect(vm.suppressSlowWarmupHintAfterSequence == false)

        // Once unlocked, style selection and cleanup toggle work normally.
        vm.selectStyle(.polishedEmail)
        #expect(vm.config.style == .polishedEmail)
        vm.setCleanupEnabled(false)
        #expect(vm.config.provider == .off)
        vm.teardown()
    }

    @Test("Cancelled quick hold-to-talk never locks Hands-Free, and trackpad rejects moves when inactive or recording")
    func cancelledHoldToTalkAndTrackpadStateGuards() async {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let capture = MockAudioCapture()
        let proxy = MockTextProxy()
        proxy.documentContextBeforeInput = "hello world"
        let vm = KeyboardViewModel(
            settingsStore: store,
            webCapture: capture,
            localTranscriber: { _, _ in "ok" },
            privateCloudPrewarmer: { _ in }
        )
        vm.bind(proxyProvider: { proxy }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)

        // 1. Cancelled touch (< 0.35 s or >= 0.35 s) must cancel rather than locking Hands-Free or transcribing.
        vm.beginHoldToTalk()
        #expect(await waitUntil { vm.state.isRecording })
        vm.endHoldToTalk(isCancelled: true)
        #expect(vm.state == .idle)
        #expect(capture.cancelCalls == 1)

        vm.beginHoldToTalk()
        #expect(await waitUntil { vm.state.isRecording })
        try? await Task.sleep(for: .milliseconds(380))
        vm.endHoldToTalk(isCancelled: true)
        #expect(vm.state == .idle)
        #expect(capture.cancelCalls == 2)

        // 2. Trackpad cursor moves are ignored when trackpad mode is inactive.
        vm.moveCursor(byCharacterOffset: -2)
        #expect(proxy.adjustedOffsets.isEmpty)

        // 3. Starting trackpad while idle succeeds and allows cursor moves.
        #expect(vm.beginTrackpadCursorMode() == true)
        vm.moveCursor(byCharacterOffset: -1)
        #expect(proxy.adjustedOffsets == [-1])
        vm.endTrackpadCursorMode()
        vm.moveCursor(byCharacterOffset: -1)
        #expect(proxy.adjustedOffsets == [-1])

        // 4. Starting trackpad while recording is rejected and moves are blocked.
        vm.toggleHandsFreeLock()
        #expect(await waitUntil { vm.state.isRecording })
        #expect(vm.beginTrackpadCursorMode() == false)
        vm.moveCursor(byCharacterOffset: 1)
        #expect(proxy.adjustedOffsets == [-1])
        vm.cancelActiveOperation()
        vm.teardown()
    }

    @Test("Stale KeyboardViewModel teardown does not evict process-wide caches owned by a newer controller")
    func staleControllerTeardownPreservesNewerControllerCaches() {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        final class ClearCounter: @unchecked Sendable {
            var vm1Clears = 0
            var vm2Clears = 0
        }
        let counter = ClearCounter()

        let sharedOwnership = KeyboardViewModel.SharedCacheOwnership()
        let vm1 = KeyboardViewModel(
            settingsStore: store,
            webCapture: MockAudioCapture(),
            localTranscriber: { _, _ in "ok" },
            privateCloudPrewarmer: { _ in },
            privateCloudCacheClearer: { counter.vm1Clears += 1 },
            sharedCacheOwnership: sharedOwnership
        )
        let vm2 = KeyboardViewModel(
            settingsStore: store,
            webCapture: MockAudioCapture(),
            localTranscriber: { _, _ in "ok" },
            privateCloudPrewarmer: { _ in },
            privateCloudCacheClearer: { counter.vm2Clears += 1 },
            sharedCacheOwnership: sharedOwnership
        )

        vm1.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)
        vm2.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)

        // Outgoing controller deallocates after incoming controller took ownership: must NOT clear shared caches.
        vm1.teardown()
        #expect(counter.vm1Clears == 0)

        // Active owner tearing down DOES clear shared caches.
        vm2.teardown()
        #expect(counter.vm2Clears == 1)
    }

    @Test("Delayed teardown owner epoch does not evict a newer controller's runtime, and verificationInconclusive keeps Retry + WAV available")
    func delayedTeardownOwnershipAndInconclusiveRetryability() async throws {
        let suite = "test.keyboard.ane.retry.\(UUID().uuidString)"
        let store = DictationSettingsStore(suiteName: suite)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var cfg = DictationConfig.default
        cfg.provider = .off
        cfg.transcriptionEngine = .cohereNano
        cfg.hapticsEnabled = false
        cfg.saveHistory = false
        cfg.autoStartOnOpen = false
        store.saveConfig(cfg)

        // 1. Coordinator-backed SharedCacheOwnership advances owner epoch on VC2 takeover so VC1's
        // delayed teardown check sees a stale epoch and preserves VC2's runtime.
        let coordinator = OnDeviceModelCoordinator()
        let ownership = KeyboardViewModel.SharedCacheOwnership(coordinator: coordinator)
        let vm1 = KeyboardViewModel(
            settingsStore: store,
            webCapture: MockAudioCapture(),
            localTranscriber: { _, _ in "ok" },
            privateCloudPrewarmer: { _ in },
            privateCloudCacheClearer: {},
            sharedCacheOwnership: ownership
        )
        let epoch1 = coordinator.currentOwnerEpoch()
        #expect(coordinator.isCurrentOwnerEpoch(epoch1) == true)

        vm1.teardown()
        let vm2 = KeyboardViewModel(
            settingsStore: store,
            webCapture: MockAudioCapture(),
            localTranscriber: { _, _ in "ok" },
            privateCloudPrewarmer: { _ in },
            privateCloudCacheClearer: {},
            sharedCacheOwnership: ownership
        )
        let epoch2 = coordinator.currentOwnerEpoch()
        #expect(epoch2 != epoch1)
        #expect(coordinator.isCurrentOwnerEpoch(epoch1) == false)
        #expect(coordinator.isCurrentOwnerEpoch(epoch2) == true)

        // Reactivating epoch1 and spawning VC3 must allocate a strictly newer epoch3 != epoch2.
        ownership.activeOwnerToken = epoch1
        #expect(coordinator.isCurrentOwnerEpoch(epoch1) == true)
        let vm3 = KeyboardViewModel(
            settingsStore: store,
            webCapture: MockAudioCapture(),
            localTranscriber: { _, _ in "ok" },
            privateCloudPrewarmer: { _ in },
            privateCloudCacheClearer: {},
            sharedCacheOwnership: ownership
        )
        let epoch3 = coordinator.currentOwnerEpoch()
        #expect(epoch3 > epoch2)
        #expect(epoch3 != epoch2)
        #expect(coordinator.isCurrentOwnerEpoch(epoch2) == false)
        #expect(coordinator.isCurrentOwnerEpoch(epoch3) == true)
        vm2.teardown()
        vm3.teardown()

        // 2. CohereNanoRuntimeError.verificationInconclusive & .loadFailed keep Retry + captured WAV available,
        // whereas affirmative .neuralEngineUnavailable does not offer Retry.
        let capture = MockAudioCapture()
        let proxy = MockTextProxy()
        final class ErrorBox: @unchecked Sendable {
            var nextError: Error = CohereNanoRuntimeError.verificationInconclusive
        }
        let errorBox = ErrorBox()
        let vm = KeyboardViewModel(
            settingsStore: store,
            webCapture: capture,
            localTranscriber: { _, _ in
                throw errorBox.nextError
            },
            retryableAudioTTL: .seconds(30)
        )
        vm.bind(proxyProvider: { proxy }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: false)

        vm.beginHoldToTalk()
        #expect(await waitUntil { vm.state.isActiveCapture && capture.startCalls == 1 })
        vm.finishRecording()
        #expect(await waitUntil {
            if case .error = vm.state { return true }
            return false
        })
        #expect(vm.canRetryLastCapture == true)

        // Retry with generic .loadFailed also remains retryable.
        errorBox.nextError = CohereNanoRuntimeError.loadFailed
        vm.retryLastDictation()
        #expect(await waitUntil {
            if case .error(let msg) = vm.state, msg.contains("couldn't start") { return true }
            return false
        })
        #expect(vm.canRetryLastCapture == true)

        // Runaway decoding also offers Retry and inserts nothing.
        errorBox.nextError = CohereNanoRuntimeError.decoderLimitReached
        vm.retryLastDictation()
        #expect(await waitUntil {
            vm.state == .error("Couldn't transcribe that recording. Please try again.")
        })
        #expect(vm.canRetryLastCapture == true)
        #expect(proxy.insertedTexts.isEmpty)

        // Affirmative .neuralEngineUnavailable is non-retryable and discards WAV.
        errorBox.nextError = CohereNanoRuntimeError.neuralEngineUnavailable
        vm.retryLastDictation()
        #expect(await waitUntil {
            if case .error(let msg) = vm.state, msg.contains("Apple Neural Engine") { return true }
            return false
        })
        #expect(vm.canRetryLastCapture == false)
    }

    @Test("StreamingInsertionSession reconciles streamed unexpanded snippet trigger to expanded final text")
    func streamingReconciliationForPostDecodeSnippetExpansion() {
        // 1. Mid-sentence expansion with leading smart spacing reconciles minimally without leaving stale trigger text.
        let proxy = MockTextProxy()
        proxy.documentContextBeforeInput = "Hey"
        let session = KeyboardViewModel.StreamingInsertionSession(documentIdentifier: proxy.documentIdentifier)

        session.applyPartial("Meet me at", to: proxy)
        session.applyPartial("Meet me at dinner spot", to: proxy)
        session.applyPartial("Meet me at dinner spot around 7.", to: proxy)
        #expect(proxy.documentContextBeforeInput == "Hey Meet me at dinner spot around 7.")

        let finalized = session.finalize(with: "Meet me at Carbone, 181 Thompson St around 7.", on: proxy)
        #expect(session.didFailDivergentReconciliation == false)
        #expect(finalized == " Meet me at Carbone, 181 Thompson St around 7.")
        #expect(proxy.documentContextBeforeInput == "Hey Meet me at Carbone, 181 Thompson St around 7.")
        #expect(proxy.deletedCount == "dinner spot around 7.".count)

        // 2. Shorter expansion replaces longer trigger cleanly.
        let shortProxy = MockTextProxy()
        let shortSession = KeyboardViewModel.StreamingInsertionSession(documentIdentifier: shortProxy.documentIdentifier)
        shortSession.applyPartial("Meet me at my spot.", to: shortProxy)
        let shortFinal = shortSession.finalize(with: "Meet me at HQ.", on: shortProxy)
        #expect(shortSession.didFailDivergentReconciliation == false)
        #expect(shortFinal == "Meet me at HQ.")
        #expect(shortProxy.documentContextBeforeInput == "Meet me at HQ.")

        // 3. Multiline streamed text with trigger on an earlier line reconciles cleanly across the newline.
        let multiProxy = MockTextProxy()
        let multiSession = KeyboardViewModel.StreamingInsertionSession(documentIdentifier: multiProxy.documentIdentifier)
        multiSession.applyPartial("Meet me at dinner spot.\nSee you soon.", to: multiProxy)
        let multiFinal = multiSession.finalize(with: "Meet me at Carbone, 181 Thompson St.\nSee you soon.", on: multiProxy)
        #expect(multiSession.didFailDivergentReconciliation == false)
        #expect(multiFinal == "Meet me at Carbone, 181 Thompson St.\nSee you soon.")
        #expect(multiProxy.documentContextBeforeInput == "Meet me at Carbone, 181 Thompson St.\nSee you soon.")

        // 4. Host smart-quote / NBSP normalization before the trigger still reconciles cleanly.
        let smartProxy = MockTextProxy()
        let smartSession = KeyboardViewModel.StreamingInsertionSession(documentIdentifier: smartProxy.documentIdentifier)
        smartSession.applyPartial("Let's meet at dinner spot around 7.", to: smartProxy)
        smartProxy.documentContextBeforeInput = "Let\u{2019}s\u{00A0}meet at dinner spot around 7."
        let smartFinal = smartSession.finalize(with: "Let's meet at Carbone, 181 Thompson St around 7.", on: smartProxy)
        #expect(smartSession.didFailDivergentReconciliation == false)
        #expect(smartFinal == "Let's meet at Carbone, 181 Thompson St around 7.")
        #expect(smartProxy.documentContextBeforeInput == "Let\u{2019}s\u{00A0}meet at Carbone, 181 Thompson St around 7.")
    }

    @Test("KeyboardViewModel inserts and persists post-decode expanded snippets across providers and supports Undo")
    func keyboardViewModelPostDecodeSnippetInsertionAndUndo() async {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var cfg = store.loadConfig()
        cfg.provider = .openAIFast
        cfg.saveHistory = true
        cfg.hapticsEnabled = false
        cfg.snippets = [
            DictationSnippet(trigger: "dinner spot", expansion: "Carbone, 181 Thompson St"),
        ]
        store.saveConfig(cfg)

        let proxy = MockTextProxy()
        let vm = KeyboardViewModel(
            settingsStore: store,
            webCapture: MockAudioCapture(),
            localTranscriberWithEngine: { _, _ in
                LocalTranscriptionOutput(text: "meet me at dinner spot around 7", engine: .cohereNano)
            },
            openAICleaner: { _, _ in
                (text: "Meet me at dinner spot around 7.", cachedTokens: 1152)
            },
            openAIKeyChecker: { true }
        )
        vm.bind(proxyProvider: { proxy }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: false)

        vm.toggleHandsFreeLock()
        #expect(await waitUntil { vm.state.isRecording })
        vm.finishRecording()

        #expect(await waitUntil { vm.state == .inserted(.cleaned) })
        #expect(proxy.documentContextBeforeInput == "Meet me at Carbone, 181 Thompson St around 7.")
        #expect(store.loadHistory().first?.cleanedText == "Meet me at Carbone, 181 Thompson St around 7.")

        // Undo removes the full expanded snippet insertion cleanly.
        #expect(vm.canUndoLastDictation == true)
        vm.undoLastDictation()
        #expect(proxy.documentContextBeforeInput == "")
    }

    @Test("KeyboardViewModel uses injected hardwareProfile to block unsupported cleanup enable on < 8 GB devices")
    func keyboardViewModelBlocksUnsupportedCleanupOnLowMemoryHardware() {
        let lowProfile = DeviceHardwareProfile(
            physicalMemory: 6_000_000_000,
            supportsApple9NeuralEngine: false,
            isAppleIntelligenceHardwareEligible: false,
            freeDiskSpaceBytes: 20_000_000_000,
            preferredLanguages: ["en-US"]
        )
        let suite = "test.cleardictation.kb.low.\(UUID().uuidString)"
        let store = DictationSettingsStore(suiteName: suite, hardwareProfile: lowProfile)
        store.setSetupChoiceConfirmed(true)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let vm = KeyboardViewModel(
            settingsStore: store,
            hardwareProfile: lowProfile,
            webCapture: MockAudioCapture()
        )
        vm.handleLoad(hostView: UIView(), hasFullAccess: true)
        vm.setCleanupEnabled(true)
        #expect(vm.config.provider == .off)
        if case .error(let msg) = vm.state {
            #expect(msg.contains("cloud cleanup provider"))
        } else {
            Issue.record("Expected unsupported-provider warning on < 8 GB hardware")
        }
    }

    @Test("Memory warning during Twin Dials Stage 2 preserves Clear Local cold warmup presentation")
    func memoryWarningPreservesTwinDialsClearLocalWarmupPresentation() {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var cfg = store.loadConfig()
        cfg.provider = .localCleanup
        cfg.transcriptionEngine = .cohereNano
        cfg.language = "en"
        cfg.hapticsEnabled = false
        store.saveConfig(cfg)

        let vm = KeyboardViewModel(
            settingsStore: store,
            webCapture: MockAudioCapture(),
            localTranscriber: { _, _ in "" }
        )
        vm.bind(proxyProvider: { nil }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)

        let stage2Start = Date()
        vm.updateWarmupSequencePhase(.speech(startedAt: stage2Start.addingTimeInterval(-12), includesCleanup: true))
        vm.updateWarmupSequencePhase(.cleanup(startedAt: stage2Start, followedSpeech: true))
        vm.updateLocalCleanupWarmupState(.init(isLoading: true, startedAt: stage2Start, followedSpeechWarmup: true))

        vm.handleMemoryWarning()

        #expect(vm.isBlockingForModelWarmup == true)
        #expect(vm.isLocalCleanupColdCompiling == true)
        #expect(vm.localCleanupWarmupStartedAt == stage2Start)
        #expect(vm.activeModelWarmupPresentation?.activeStage == .cleanup)
        #expect(vm.activeModelWarmupPresentation?.includesBothStages == true)
        #expect(vm.activeModelWarmupPresentation?.speechDialStatus == .done)
        #expect(vm.activeModelWarmupPresentation?.cleanupDialStatus == .active)

        vm.updateLocalCleanupWarmupState(.idle)
        vm.updateWarmupSequencePhase(.idle)
        vm.teardown()
    }

    @Test("KeyboardViewModel surfaces setupIssue for unconfirmed setup, active download, and missing Clear Cleanup while keeping utility keys working")
    func keyboardSetupIssueGatingAndUtilityKeys() async {
        let suite = "cleardictation.test.kb.setupissue.\(UUID().uuidString)"
        let enProfile = DeviceHardwareProfile(
            physicalMemory: 8_000_000_000,
            supportsApple9NeuralEngine: true,
            isAppleIntelligenceHardwareEligible: true,
            freeDiskSpaceBytes: 20_000_000_000,
            preferredLanguages: ["en-US"]
        )
        let store = DictationSettingsStore(
            suiteName: suite,
            hardwareProfile: enProfile,
            isCohereNanoInstalled: false,
            isClearLocalInstalled: false
        )
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let modelFlags = OSAllocatedUnfairLock(initialState: (cohere: false, cleanup: false))
        let capture = MockAudioCapture()
        let proxy = MockTextProxy()
        let vm = KeyboardViewModel(
            settingsStore: store,
            hardwareProfile: enProfile,
            webCapture: capture,
            localTranscriber: { _, _ in "hello" },
            cohereModelInstalledChecker: { modelFlags.withLock { $0.cohere } },
            localCleanupModelInstalledChecker: { modelFlags.withLock { $0.cleanup } }
        )
        vm.bind(proxyProvider: { proxy }, advanceInputMode: {}, handleInputModeList: { _, _ in })

        // 1. Without Full Access -> .fullAccessRequired.
        vm.handleAppear(hostView: UIView(), hasFullAccess: false, needsInputModeSwitchKey: true)
        #expect(vm.setupIssue == .fullAccessRequired)

        // 2. Full Access granted on fresh install before Step 3 -> .setupIncomplete (even after recording Full Access).
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)
        #expect(store.hasVerifiedKeyboardFullAccess() == true)
        #expect(vm.setupIssue == .setupIncomplete)

        // Utility keys (Space / Return / Backspace) still work during setup gating (App Store Guideline 4.4.1).
        vm.insertSpace()
        vm.insertReturn()
        #expect(proxy.insertedTexts == [" ", "\n"])
        vm.deleteBackward()
        #expect(proxy.deletedCount == 1)

        // 3. After confirming On-Device choice, missing Clear Speech + Clear Cleanup -> .modelSetupRequired.
        var cfg = store.loadConfig()
        cfg.transcriptionEngine = .cohereNano
        cfg.provider = .localCleanup
        cfg.autoStartOnOpen = true
        store.setSetupChoiceConfirmed(true)
        store.saveConfig(cfg)
        vm.refreshEnvironment()
        #expect(vm.setupIssue == .modelSetupRequired)

        // Auto-start must stay suppressed while setupIssue is non-nil.
        vm.handleDidAppear()
        try? await Task.sleep(for: .milliseconds(20))
        #expect(vm.state.isRecording == false)

        // 4. Active download heartbeat flips setupIssue cleanly to .modelsDownloading.
        store.recordActiveModelDownloadHeartbeat()
        vm.refreshEnvironment()
        #expect(vm.setupIssue == .modelsDownloading)

        // 5. Clear Speech finishes while Clear Cleanup is still downloading -> STILL gated (.modelsDownloading),
        //    never silently dropping to raw speech!
        modelFlags.withLock { $0.cohere = true }
        vm.refreshEnvironment()
        #expect(vm.setupIssue == .modelsDownloading)

        // Download stops without Clear Cleanup installed -> .modelSetupRequired.
        store.clearActiveModelDownloadHeartbeat()
        vm.refreshEnvironment()
        #expect(vm.setupIssue == .modelSetupRequired)

        // 6. Both Clear Speech and Clear Cleanup installed -> setupIssue clears cleanly!
        modelFlags.withLock { $0.cleanup = true }
        vm.refreshEnvironment()
        #expect(vm.setupIssue == nil)
        vm.teardown()
    }

    @Test("Opening keyboard while Clear Cleanup is still downloading does not prematurely warm Clear Speech")
    func downloadingClearCleanupDefersSpeechWarmupForTwinDials() {
        let suite = "cleardictation.test.kb.deferwarmup.\(UUID().uuidString)"
        let enProfile = DeviceHardwareProfile(
            physicalMemory: 12_000_000_000,
            supportsApple9NeuralEngine: true,
            isAppleIntelligenceHardwareEligible: true,
            freeDiskSpaceBytes: 20_000_000_000,
            preferredLanguages: ["en-US"]
        )
        let store = DictationSettingsStore(
            suiteName: suite,
            hardwareProfile: enProfile,
            isCohereNanoInstalled: false,
            isClearLocalInstalled: false
        )
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var cfg = store.loadConfig()
        cfg.transcriptionEngine = .cohereNano
        cfg.provider = .localCleanup
        store.setSetupChoiceConfirmed(true)
        store.saveConfig(cfg)
        store.recordActiveModelDownloadHeartbeat()

        let modelFlags = OSAllocatedUnfairLock(initialState: (cohere: true, cleanup: false))
        var warmedEngines: [TranscriptionEngine] = []
        let capture = MockAudioCapture()
        let vm = KeyboardViewModel(
            settingsStore: store,
            hardwareProfile: enProfile,
            webCapture: capture,
            localTranscriber: { _, _ in "hello" },
            cohereModelInstalledChecker: { modelFlags.withLock { $0.cohere } },
            localCleanupModelInstalledChecker: { modelFlags.withLock { $0.cleanup } },
            localSTTWarmupHandler: { engine in warmedEngines.append(engine) }
        )
        vm.bind(proxyProvider: { nil }, advanceInputMode: {}, handleInputModeList: { _, _ in })

        // Clear Speech is installed while Clear Cleanup is still downloading -> .modelsDownloading.
        // Neither capture nor Clear Speech may prewarm yet (so Twin Dials starts atomically once both land).
        let host = UIView()
        vm.handleLoad(hostView: host, hasFullAccess: true)
        vm.handleAppear(hostView: host, hasFullAccess: true, needsInputModeSwitchKey: true)
        #expect(vm.setupIssue == .modelsDownloading)
        #expect(warmedEngines.isEmpty)
        #expect(capture.prewarmCalls == 0)

        // Once Clear Cleanup finishes installing and heartbeat clears, appearing unlocks warmup cleanly.
        modelFlags.withLock { $0.cleanup = true }
        store.clearActiveModelDownloadHeartbeat()
        vm.handleAppear(hostView: host, hasFullAccess: true, needsInputModeSwitchKey: true)
        #expect(vm.setupIssue == nil)
        #expect(warmedEngines == [.cohereNano])
        #expect(capture.prewarmCalls == 1)
        vm.teardown()
    }
}

@Suite("AppViewModel")
@MainActor
struct AppViewModelCompatibilityTests {
    @Test("Setup completes in two steps without warnings on non-Apple-Intelligence hardware")
    func nonAppleIntelligenceSetupCompletesCleanly() {
        let suite = "test.cleardictation.appvm.\(UUID().uuidString)"
        let store = DictationSettingsStore(suiteName: suite)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var pccConfig = DictationConfig.default
        pccConfig.provider = .applePrivateCloud
        store.saveConfig(pccConfig)

        let lowHardware = DeviceHardwareProfile(
            physicalMemory: 6_000_000_000,
            supportsApple9NeuralEngine: false,
            isAppleIntelligenceHardwareEligible: false,
            freeDiskSpaceBytes: 20_000_000_000,
            preferredLanguages: ["en-US"]
        )
        let ineligible = AppViewModel(
            settingsStore: store,
            hardwareProfile: lowHardware,
            micPermission: .granted,
            isKeyboardEnabled: true,
            appleAvailability: .deviceNotEligible,
            pccAvailability: .deviceNotEligible,
            cohereInstalledChecker: { false }
        )
        #expect(!ineligible.isAppleCleanupSupported)
        #expect(!ineligible.isCleanupReady)
        #expect(!ineligible.needsCleanupAttention)
        #expect(ineligible.totalSetupSteps == 3)
        #expect(ineligible.completedSetupSteps == 2)
        #expect(!ineligible.isSetupComplete)

        // Switching to Apple Speech + Off completes all 3 unified setup steps cleanly on < 8 GB hardware.
        ineligible.selectTranscriptionEngine(.appleSpeech)
        ineligible.selectProvider(.off)
        #expect(ineligible.completedSetupSteps == 3)
        #expect(ineligible.isSetupComplete)

        // Restore saved PCC config for the eligible-hardware assertions below.
        store.saveConfig(pccConfig)

        let eligibleHardware = DeviceHardwareProfile(
            physicalMemory: 8_000_000_000,
            supportsApple9NeuralEngine: true,
            isAppleIntelligenceHardwareEligible: true,
            freeDiskSpaceBytes: 20_000_000_000,
            preferredLanguages: ["en-US"]
        )
        // Eligible hardware with Apple Intelligence off still surfaces Cleanup attention while remaining 3-step.
        let appleOff = AppViewModel(
            settingsStore: store,
            hardwareProfile: eligibleHardware,
            micPermission: .granted,
            isKeyboardEnabled: true,
            appleAvailability: .appleIntelligenceNotEnabled,
            pccAvailability: .systemNotReady,
            cohereInstalledChecker: { true }
        )
        #expect(appleOff.isAppleCleanupSupported)
        #expect(!appleOff.isCleanupReady)
        #expect(appleOff.needsCleanupAttention)
        #expect(appleOff.totalSetupSteps == 3)
        #expect(appleOff.completedSetupSteps == 2)
        #expect(!appleOff.isSetupComplete)

        // Eligible hardware with PCC ready AND Clear Speech uninstalled stays incomplete until Clear Speech installs.
        let missingSpeech = AppViewModel(
            settingsStore: store,
            hardwareProfile: eligibleHardware,
            micPermission: .granted,
            isKeyboardEnabled: true,
            pccAvailability: .available(approachingLimit: false),
            cohereInstalledChecker: { false }
        )
        #expect(missingSpeech.isSpeechReady == false)
        #expect(missingSpeech.isSetupComplete == false)

        // Eligible hardware with PCC ready and Clear Speech installed completes all 3 steps cleanly.
        let eligibleReady = AppViewModel(
            settingsStore: store,
            hardwareProfile: eligibleHardware,
            micPermission: .granted,
            isKeyboardEnabled: true,
            pccAvailability: .available(approachingLimit: false),
            cohereInstalledChecker: { true }
        )
        #expect(eligibleReady.isAppleCleanupSupported)
        #expect(eligibleReady.isSpeechReady)
        #expect(eligibleReady.isCleanupReady)
        #expect(!eligibleReady.needsCleanupAttention)
        #expect(eligibleReady.totalSetupSteps == 3)
        #expect(eligibleReady.completedSetupSteps == 3)
        #expect(eligibleReady.isSetupComplete)
    }

    @Test("AppViewModel enforces hardware-aware defaults, guards < 8 GB cleanup toggles, and supports starting with Apple Private Cloud")
    func hardwareAwareAppViewModelFlows() {
        // 1. < 8 GB fresh install: Apple Speech + Off, displayActiveProvider is nil, toggle/style do not restore unsupported PCC.
        let lowSuite = "test.cleardictation.appvm.low.\(UUID().uuidString)"
        let lowProfile = DeviceHardwareProfile(
            physicalMemory: 6_000_000_000,
            supportsApple9NeuralEngine: false,
            isAppleIntelligenceHardwareEligible: false,
            freeDiskSpaceBytes: 20_000_000_000,
            preferredLanguages: ["en-US"]
        )
        let lowStore = DictationSettingsStore(suiteName: lowSuite, hardwareProfile: lowProfile)
        defer { UserDefaults.standard.removePersistentDomain(forName: lowSuite) }

        let lowVM = AppViewModel(
            settingsStore: lowStore,
            hardwareProfile: lowProfile,
            micPermission: .granted,
            isKeyboardEnabled: true,
            appleAvailability: .deviceNotEligible,
            pccAvailability: .deviceNotEligible
        )
        #expect(lowVM.config.transcriptionEngine == .appleSpeech)
        #expect(lowVM.config.provider == .off)
        #expect(lowVM.displayActiveProvider == nil)
        #expect(lowVM.hasConfirmedSetupChoice == false)
        #expect(lowVM.isSetupComplete == false)
        #expect(lowVM.totalSetupSteps == 3)
        #expect(lowVM.setCleanupEnabled(true) == false)
        #expect(lowVM.config.provider == .off)
        #expect(lowVM.selectStyle(.conciseChat) == false)
        #expect(lowVM.config.provider == .off)

        // Editing Dictionary before Step 3 must NOT falsely confirm the setup choice.
        lowVM.upsertVocabularyTerm(term: "Conor", rule: "son's name")
        #expect(lowVM.hasConfirmedSetupChoice == false)
        #expect(lowStore.hasConfirmedSetupChoice() == false)

        // Committing Speech Only in Step 3 confirms setup and completes all 3 steps on < 8 GB hardware.
        if let speechOnlyOption = lowVM.onboardingSetupPlan.options.first(where: { $0.kind == .speechOnly }) {
            lowVM.commitSetupOption(speechOnlyOption)
        } else {
            Issue.record("Expected Speech Only option on < 8 GB hardware")
        }
        #expect(lowVM.hasConfirmedSetupChoice == true)
        #expect(lowVM.isSetupComplete == true)

        // Picking ChatGPT while Off remembers ChatGPT and allows toggling AI Cleanup on.
        lowVM.selectActiveProvider(.chatGPT)
        #expect(lowVM.config.provider == .off)
        #expect(lowVM.displayActiveProvider == .chatGPT)
        #expect(lowVM.setCleanupEnabled(true) == true)
        #expect(lowVM.config.provider == .chatGPT)

        // 2. 8 GB+ English fresh install: Cohere Nano + Clear Local, and the Apple Private Cloud setup option switches to Apple Speech + PCC.
        let enSuite = "test.cleardictation.appvm.en8.\(UUID().uuidString)"
        let enProfile = DeviceHardwareProfile(
            physicalMemory: 8_000_000_000,
            supportsApple9NeuralEngine: true,
            isAppleIntelligenceHardwareEligible: true,
            freeDiskSpaceBytes: 20_000_000_000,
            preferredLanguages: ["en-US"]
        )
        let enStore = DictationSettingsStore(suiteName: enSuite, hardwareProfile: enProfile)
        defer { UserDefaults.standard.removePersistentDomain(forName: enSuite) }

        let enVM = AppViewModel(
            settingsStore: enStore,
            hardwareProfile: enProfile,
            micPermission: .granted,
            isKeyboardEnabled: true,
            pccAvailability: .available(approachingLimit: false),
            localCleanupInstalledChecker: { false }
        )
        #expect(enVM.config.transcriptionEngine == .cohereNano)
        #expect(enVM.config.provider == .localCleanup)
        #expect(enVM.recommendedSpeechEngine == .cohereNano)
        #expect(enVM.recommendedCleanupProvider == .localCleanup)
        #expect(enVM.isCleanupReady == false)

        enVM.commitSetupOption(OnboardingSetupOption(
            kind: .applePrivateCloud, title: "Apple Private Cloud", subtitle: "", metadata: "", badge: nil,
            primaryActionTitle: "", speechEngine: .appleSpeech, cleanupProvider: .applePrivateCloud,
            requiresCohereDownload: false, requiresClearLocalDownload: false, requiresChatGPTSignIn: false
        ))
        #expect(enVM.config.transcriptionEngine == .appleSpeech)
        #expect(enVM.config.provider == .applePrivateCloud)
        #expect(enVM.isCleanupReady == true)

        // Keeping already-installed Cohere Nano switches only cleanup to Apple Private Cloud.
        enVM.selectTranscriptionEngine(.cohereNano)
        enVM.selectProvider(.localCleanup)
        enVM.selectProvider(.applePrivateCloud)
        #expect(enVM.config.transcriptionEngine == .cohereNano)
        #expect(enVM.config.provider == .applePrivateCloud)

        // 3. 8 GB+ Spanish fresh install: Cohere Nano + Apple Private Cloud + Spanish language.
        let esSuite = "test.cleardictation.appvm.es8.\(UUID().uuidString)"
        let esProfile = DeviceHardwareProfile(
            physicalMemory: 8_000_000_000,
            supportsApple9NeuralEngine: true,
            isAppleIntelligenceHardwareEligible: true,
            freeDiskSpaceBytes: 20_000_000_000,
            preferredLanguages: ["es-ES"]
        )
        let esStore = DictationSettingsStore(suiteName: esSuite, hardwareProfile: esProfile)
        defer { UserDefaults.standard.removePersistentDomain(forName: esSuite) }

        let esVM = AppViewModel(
            settingsStore: esStore,
            hardwareProfile: esProfile,
            micPermission: .granted,
            isKeyboardEnabled: true,
            pccAvailability: .available(approachingLimit: false)
        )
        #expect(esVM.config.transcriptionEngine == .cohereNano)
        #expect(esVM.config.provider == .applePrivateCloud)
        #expect(esVM.currentLanguage == .spanish)
        #expect(esVM.recommendedCleanupProvider == .applePrivateCloud)
    }

    @Test("ModelSetupCoordinator overlaps Clear Cleanup after Clear Speech verifies, reports combined progress, pulses heartbeat, and resumes after background pause")
    func modelSetupCoordinatorSequentialChaining() {
        @MainActor
        final class FakeCohere: CohereDownloadControlling {
            var state: CohereNanoDownloadManager.State = .notInstalled
            var isInstalled: Bool { if case .ready = state { return true }; return false }
            var isBusy: Bool {
                switch state {
                case .downloading, .preparing: true
                default: false
                }
            }
            var isKeyboardHardwareEligible = true
            var partialDownloadBytes: Int64 = 0
            var isPausedForBackground = false
            var onReadyForNextDownload: (() -> Void)?
            var onDownloadCompleted: ((Bool) -> Void)?
            var onDownloadPausedForBackground: (() -> Void)?
            var startCalls = 0
            var cancelCalls = 0
            var resumeCalls = 0

            func startDownload() {
                startCalls += 1
                isPausedForBackground = false
                state = .downloading(received: partialDownloadBytes, total: CohereNanoModelStore.release.bytes)
            }
            func cancelDownload() {
                cancelCalls += 1
                isPausedForBackground = false
                partialDownloadBytes = 0
                state = .notInstalled
                onDownloadCompleted?(false)
            }
            func enterPreparingAndNotifyVerified() {
                state = .preparing
                onReadyForNextDownload?()
            }
            func resumeIfPausedForBackground() {
                guard isPausedForBackground else { return }
                resumeCalls += 1
                startDownload()
            }
            func simulateBackgroundPause(received: Int64) {
                partialDownloadBytes = received
                isPausedForBackground = true
                state = .notInstalled
                onDownloadPausedForBackground?()
            }
            func finish(succeeded: Bool) {
                isPausedForBackground = false
                if succeeded {
                    partialDownloadBytes = 0
                    state = .ready(bytesOnDisk: CohereNanoModelStore.release.bytes)
                } else {
                    state = .failed("Network lost")
                }
                onDownloadCompleted?(succeeded)
            }
        }

        @MainActor
        final class FakeLocalCleanup: LocalCleanupDownloadControlling {
            var state: LocalCleanupDownloadManager.State = .notInstalled
            var isInstalled: Bool { if case .ready = state { return true }; return false }
            var isBusy: Bool {
                switch state {
                case .downloading, .preparing: true
                default: false
                }
            }
            var isKeyboardHardwareEligible = true
            var isDownloadConfigured = true
            var partialDownloadBytes: Int64 = 0
            var isPausedForBackground = false
            var onDownloadCompleted: ((Bool) -> Void)?
            var onDownloadPausedForBackground: (() -> Void)?
            var startCalls = 0
            var cancelCalls = 0
            var resumeCalls = 0

            func startDownload() {
                startCalls += 1
                isPausedForBackground = false
                state = .downloading(received: partialDownloadBytes, total: LocalCleanupModelStore.release.bytes)
            }
            func cancelDownload() {
                cancelCalls += 1
                isPausedForBackground = false
                partialDownloadBytes = 0
                state = .notInstalled
                onDownloadCompleted?(false)
            }
            func resumeIfPausedForBackground() {
                guard isPausedForBackground else { return }
                resumeCalls += 1
                startDownload()
            }
            func simulateBackgroundPause(received: Int64) {
                partialDownloadBytes = received
                isPausedForBackground = true
                state = .notInstalled
                onDownloadPausedForBackground?()
            }
        }

        let suite = "test.cleardictation.coordinator.\(UUID().uuidString)"
        let store = DictationSettingsStore(suiteName: suite)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let cohere = FakeCohere()
        let local = FakeLocalCleanup()
        let coordinator = ModelSetupCoordinator(cohere: cohere, localCleanup: local, settingsStore: store)

        // Accurate hardware-measured keyboard setup duration copy across all combinations.
        #expect(ModelSetupCoordinator.keyboardOptimizationDurationText(needsCohere: true, needsLocalCleanup: true) == "About 55 seconds")
        #expect(ModelSetupCoordinator.keyboardOptimizationDurationText(needsCohere: false, needsLocalCleanup: true) == "About 40 seconds")
        #expect(ModelSetupCoordinator.keyboardOptimizationDurationText(needsCohere: true, needsLocalCleanup: false) == "About 15 seconds")

        // Pending bytes include both when neither is installed.
        #expect(
            coordinator.pendingBytes(needsCohere: true, needsLocalCleanup: true)
                == CohereNanoModelStore.release.bytes + LocalCleanupModelStore.release.bytes
        )

        // Starting both starts Clear Speech first, queues Clear Cleanup, and records keyboard heartbeat.
        coordinator.startDownloads(needsCohere: true, needsLocalCleanup: true)
        #expect(cohere.startCalls == 1)
        #expect(local.startCalls == 0)
        #expect(coordinator.isLocalCleanupQueuedAfterCohere == true)
        #expect(coordinator.localCleanupStatus() == .queued)
        #expect(coordinator.isDownloadingAny == true)
        #expect(store.isModelDownloadActive() == true)

        // Combined progress reflects stage 1 of 2 cleanly.
        cohere.state = .downloading(received: 100_000_000, total: CohereNanoModelStore.release.bytes)
        let stage1 = coordinator.combinedProgress(includesCohere: true, includesLocalCleanup: true)
        #expect(stage1.receivedBytes == 100_000_000)
        #expect(stage1.phaseTitle == "1 of 2 · Clear Speech")

        // Background pause preserves the queued Clear Cleanup and auto-resumes silently on foreground return.
        cohere.simulateBackgroundPause(received: 180_000_000)
        #expect(coordinator.hasBackgroundPausedDownload == true)
        #expect(coordinator.isLocalCleanupQueuedAfterCohere == true)
        coordinator.resumeBackgroundInterruptedDownloadsIfNeeded()
        #expect(cohere.resumeCalls == 1)
        #expect(coordinator.hasBackgroundPausedDownload == false)

        // Clear Speech failure clears the queue, stops heartbeat, and does NOT start Clear Cleanup.
        cohere.finish(succeeded: false)
        #expect(coordinator.isLocalCleanupQueuedAfterCohere == false)
        #expect(local.startCalls == 0)
        #expect(coordinator.isDownloadingAny == false)
        #expect(store.isModelDownloadActive() == false)

        // Retrying both and verifying Clear Speech overlaps Clear Cleanup download immediately while Clear Speech prepares.
        coordinator.startDownloads(needsCohere: true, needsLocalCleanup: true)
        #expect(cohere.startCalls == 3)
        #expect(coordinator.isLocalCleanupQueuedAfterCohere == true)
        cohere.enterPreparingAndNotifyVerified()
        #expect(coordinator.isLocalCleanupQueuedAfterCohere == false)
        #expect(local.startCalls == 1)
        #expect(coordinator.cohereStatus() == .preparing)
        #expect(coordinator.isDownloadingAny == true)

        // Finishing Cohere afterward does not double-start Clear Local.
        cohere.finish(succeeded: true)
        #expect(local.startCalls == 1)
        #expect(coordinator.cohereStatus() == .installed)
        #expect(coordinator.isDownloadingAny == true)

        local.state = .downloading(received: 250_000_000, total: LocalCleanupModelStore.release.bytes)
        let stage2 = coordinator.combinedProgress(includesCohere: true, includesLocalCleanup: true)
        #expect(stage2.receivedBytes == CohereNanoModelStore.release.bytes + 250_000_000)
        #expect(stage2.phaseTitle == "2 of 2 · Clear Cleanup")

        // Cancelling stops active Clear Cleanup download cleanly and clears heartbeat while preserving Clear Speech.
        coordinator.cancelAllDownloads()
        #expect(local.cancelCalls == 1)
        #expect(cohere.cancelCalls == 0)
        #expect(coordinator.cohereStatus() == .installed)
        #expect(coordinator.isDownloadingAny == false)
        #expect(store.isModelDownloadActive() == false)

        // Fallback sequential chaining: if Clear Speech finishes without firing `onReadyForNextDownload`
        // (e.g. tight disk space), Clear Cleanup still starts automatically on `onDownloadCompleted(true)`.
        cohere.state = .notInstalled
        local.state = .notInstalled
        coordinator.startDownloads(needsCohere: true, needsLocalCleanup: true)
        #expect(local.startCalls == 1)
        cohere.finish(succeeded: true)
        #expect(local.startCalls == 2)
    }

    @Test("AppViewModel creates, updates, deduplicates, and deletes individual voice snippets")
    func snippetsCRUDPersistsCleanly() throws {
        let suite = "test.cleardictation.snippets.\(UUID().uuidString)"
        let store = DictationSettingsStore(suiteName: suite)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let vm = AppViewModel(
            settingsStore: store,
            micPermission: .granted,
            isKeyboardEnabled: true,
            pccAvailability: .available(approachingLimit: false)
        )

        vm.upsertSnippet(trigger: "my email", expansion: "shamir@example.com")
        vm.upsertSnippet(trigger: "calendar link", expansion: "https://cal.com/shamir")
        #expect(vm.sortedSnippets.map(\.trigger) == ["calendar link", "my email"])
        #expect(store.loadConfig().snippets.count == 2)

        // Case-insensitive duplicate trigger updates existing snippet instead of creating a duplicate.
        vm.upsertSnippet(trigger: "MY EMAIL", expansion: "new@example.com")
        #expect(vm.config.snippets.count == 2)
        #expect(vm.config.effectiveSnippets["MY EMAIL"] == "new@example.com")

        let calendar = try #require(vm.config.snippets.first { $0.trigger == "calendar link" })
        let email = try #require(vm.config.snippets.first { $0.trigger == "MY EMAIL" })
        vm.deleteSnippet(id: calendar.id)
        #expect(vm.config.snippets == [email])
        #expect(store.loadConfig().snippets == [email])

        vm.deleteSnippet(id: email.id)
        #expect(vm.config.snippets.isEmpty)
        #expect(store.loadConfig().snippets.isEmpty)
    }

    @Test("AppViewModel treats CleanupProvider.off as ready without blocking setup or needing attention")
    func cleanupOffMarksSetupReady() {
        let suite = "test.cleardictation.cleanupoff.\(UUID().uuidString)"
        let store = DictationSettingsStore(suiteName: suite)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var cfg = DictationConfig.default
        cfg.provider = .off
        store.saveConfig(cfg)

        let vm = AppViewModel(
            settingsStore: store,
            micPermission: .granted,
            isKeyboardEnabled: true,
            pccAvailability: .systemNotReady,
            cohereInstalledChecker: { true }
        )
        #expect(vm.isAppleCleanupSupported)
        #expect(vm.isCleanupReady)
        #expect(!vm.needsCleanupAttention)
        #expect(vm.isSetupComplete)
    }

    @Test("AppViewModel routes settings, cleanup, dictation, and legacy deep links to unified destinations")
    func deepLinksRouteToConsolidatedPages() {
        let suite = "test.cleardictation.deeplinks.\(UUID().uuidString)"
        let store = DictationSettingsStore(suiteName: suite)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let vm = AppViewModel(
            settingsStore: store,
            micPermission: .granted,
            isKeyboardEnabled: true,
            pccAvailability: .available(approachingLimit: false)
        )

        for target in ["settings", "cleanup", "dictation", "style", "prompt", "keys"] {
            vm.handleDeepLink(URL(string: "cleardictation://\(target)")!)
            #expect(vm.navigationPath == [.settings])
            #expect(!vm.isOnboardingPresented)
        }

        vm.handleDeepLink(URL(string: "cleardictation://dictionary")!)
        #expect(vm.navigationPath == [.dictionary])

        vm.handleDeepLink(URL(string: "cleardictation://history")!)
        #expect(vm.navigationPath == [.history])

        vm.navigationPath.append(.historyDetail(UUID()))
        vm.handleDeepLink(URL(string: "cleardictation://privacy")!)
        #expect(vm.navigationPath == [.history])

        vm.handleDeepLink(URL(string: "cleardictation://playground")!)
        #expect(vm.isEditingScratchpad)
        #expect(vm.navigationPath.isEmpty)

        vm.playgroundText = "Keep this draft"
        vm.handleDeepLink(URL(string: "cleardictation://snippets")!)
        #expect(vm.navigationPath == [.snippets])
        #expect(!vm.isEditingScratchpad)
        #expect(vm.playgroundText == "Keep this draft")

        vm.handleDeepLink(URL(string: "cleardictation://setup")!)
        #expect(vm.isOnboardingPresented)
    }

    @Test("AppViewModel exports and imports .cleardict dictionary and snippet templates cleanly")
    func templateExportAndImportLifecycle() throws {
        let suite = "test.cleardictation.templates.\(UUID().uuidString)"
        let store = DictationSettingsStore(suiteName: suite)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let vm = AppViewModel(
            settingsStore: store,
            micPermission: .granted,
            isKeyboardEnabled: true,
            pccAvailability: .available(approachingLimit: false)
        )

        // Empty selections produce nil export templates.
        #expect(vm.makeTemplate(for: .general) == nil)
        #expect(vm.makeSnippetsTemplate() == nil)

        // Populate a custom dictionary & export to a temporary .cleardict file.
        let custom = vm.createCustomDictionary(name: "Legal", linkedStyles: [.conciseChat, .polishedEmail])
        vm.upsertVocabularyTerm(in: .custom(custom.id), term: "Voir Dire", rule: "Jury selection process")
        vm.upsertVocabularyTerm(in: .custom(custom.id), term: "Amicus Curiae", rule: "Friend of the court brief")

        let exported = try #require(vm.makeTemplate(for: .custom(custom.id)))
        #expect(exported.name == "Legal")
        #expect(exported.entries.count == 2)
        #expect(exported.linkedStyles == [.conciseChat, .polishedEmail])

        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("test-\(UUID().uuidString).cleardict")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        try exported.encodeJSON().write(to: fileURL)

        // Opening a .cleardict file via handleDeepLink stages pendingImportTemplate.
        vm.handleDeepLink(fileURL)
        let staged = try #require(vm.pendingImportTemplate)
        #expect(staged.name == "Legal")
        #expect(staged.entries.count == 2)

        // Import as new dictionary navigates to Dictionary and selects it.
        vm.showScratchpad()
        let importedDict = vm.importDictionaryAsNew(
            from: staged,
            name: "Litigation Team",
            linkedStyles: [.polishedEmail]
        )
        #expect(importedDict.name == "Litigation Team")
        #expect(importedDict.entries.count == 2)
        #expect(vm.navigationPath == [.dictionary])
        #expect(!vm.isEditingScratchpad)
        #expect(vm.selectedDictionarySelection == .custom(importedDict.id))

        // Merge into General preserves existing custom rule when overwriteExisting is false.
        vm.upsertVocabularyTerm(in: .general, term: "voir dire", rule: "Keep my note")
        let mergeSummary = vm.mergeDictionary(from: staged, into: .general, overwriteExisting: false)
        #expect(mergeSummary.addedCount == 1)
        #expect(mergeSummary.unchangedCount == 1)
        #expect(vm.config.vocabulary["voir dire"] == "Keep my note")
        #expect(vm.config.vocabulary["Amicus Curiae"] == "Friend of the court brief")

        // Snippets pack export & merge navigates directly to Snippets.
        let snippetsPack = ClearDictTemplate.snippetsPack(
            name: "Team Snippets",
            snippets: [DictationSnippet(trigger: "office address", expansion: "123 Main St, Suite 400")]
        )
        let snippetSummary = vm.mergeSnippets(from: snippetsPack, overwriteExisting: false)
        #expect(snippetSummary.addedCount == 1)
        #expect(vm.navigationPath == [.snippets])
        #expect(vm.makeSnippetsTemplate()?.snippets.count == 1)
    }

    @Test("AppViewModel preserves user files in non-app Inbox folders, merges keyboard style/language safely, deduplicates edits, and queues root sheets")
    func inboxSafetyConfigMergeDedupAndSheetQueuing() throws {
        let suite = "test.cleardictation.appvm.hardening.\(UUID().uuidString)"
        let store = DictationSettingsStore(suiteName: suite)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let vm = AppViewModel(
            settingsStore: store,
            micPermission: .granted,
            isKeyboardEnabled: true,
            pccAvailability: .available(approachingLimit: false)
        )

        // 1. A user file inside an arbitrary folder named "Inbox" must NEVER be deleted on import.
        let fakeInboxDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("user-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("Inbox", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeInboxDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fakeInboxDir.deletingLastPathComponent()) }

        let templateFile = fakeInboxDir.appendingPathComponent("keepme.cleardict")
        let template = ClearDictTemplate.dictionary(name: "KeepMe", entries: ["SwiftUI": "Apple UI framework"])
        try template.encodeJSON().write(to: templateFile)
        #expect(AppViewModel.isInsideAppDocumentsInbox(templateFile) == false)

        // Open onboarding first so we also test root sheet queuing without UIKit collision.
        vm.isOnboardingPresented = true
        vm.importTemplate(fromFileURL: templateFile, cleanInboxCopy: true)
        #expect(FileManager.default.fileExists(atPath: templateFile.path))
        #expect(vm.activeRootSheet == nil) // Dismissed onboarding first...
        #expect(vm.pendingImportTemplate?.name == "KeepMe")
        vm.presentQueuedRootSheetIfNeeded()
        if case .importTemplate(let presented) = vm.activeRootSheet {
            #expect(presented.name == "KeepMe")
        } else {
            Issue.record("Expected queued importTemplate sheet to become active on dismiss")
        }

        // 2. 3-way config merge: keyboard changes style & language on disk while app edits dictionary.
        var diskConfig = store.loadConfig()
        diskConfig.style = .polishedEmail
        diskConfig.language = "es"
        store.saveConfig(diskConfig)

        vm.upsertVocabularyTerm(in: .general, term: "PostgreSQL", rule: "Database")
        let afterSave = store.loadConfig()
        #expect(afterSave.style == .polishedEmail)
        #expect(afterSave.language == "es")
        #expect(afterSave.vocabulary["PostgreSQL"] == "Database")

        // 3. Case-insensitive deduplication on vocabulary upsert and snippet edit.
        vm.upsertVocabularyTerm(in: .general, term: "postgresql", rule: "Relational DB")
        #expect(vm.config.vocabulary.count == 1)
        #expect(vm.config.vocabulary["postgresql"] == "Relational DB")

        vm.upsertSnippet(trigger: "my email", expansion: "a@example.com")
        vm.upsertSnippet(trigger: "work email", expansion: "b@example.com")
        #expect(vm.config.snippets.count == 2)
        if let secondID = vm.config.snippets.first(where: { $0.trigger == "work email" })?.id {
            // Renaming snippet B onto snippet A's trigger must merge/deduplicate instead of keeping two.
            vm.upsertSnippet(id: secondID, trigger: "MY EMAIL", expansion: "merged@example.com")
        }
        #expect(vm.config.snippets.count == 1)
        #expect(vm.config.snippets.first?.expansion == "merged@example.com")
    }

    @Test("AppViewModel registers durable UndoManager actions for deleted terms, snippets, and history items")
    func durableUndoManagerRestoresDeletes() {
        let suite = "test.cleardictation.undo.\(UUID().uuidString)"
        let store = DictationSettingsStore(suiteName: suite)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        var pccConfig = DictationConfig.default
        pccConfig.provider = .applePrivateCloud
        store.saveConfig(pccConfig)

        let vm = AppViewModel(
            settingsStore: store,
            micPermission: .granted,
            isKeyboardEnabled: true,
            pccAvailability: .available(approachingLimit: false)
        )
        let undoManager = UndoManager()
        vm.undoManager = undoManager

        // Delete & Undo dictionary term via UndoManager even after toast disappears.
        vm.upsertVocabularyTerm(in: .general, term: "ClearDictation", rule: "App name")
        vm.deleteVocabularyTerm("ClearDictation", in: .general)
        #expect(vm.config.vocabulary["ClearDictation"] == nil)
        #expect(undoManager.canUndo == true)
        undoManager.undo()
        #expect(vm.config.vocabulary["ClearDictation"] == "App name")

        // Delete & Undo voice snippet via UndoManager.
        vm.upsertSnippet(trigger: "my email", expansion: "shamir@example.com")
        let snippetID = vm.config.snippets.first?.id
        #expect(snippetID != nil)
        if let snippetID {
            vm.deleteSnippet(id: snippetID)
            #expect(vm.config.snippets.isEmpty)
            undoManager.undo()
            #expect(vm.config.snippets.count == 1)
            #expect(vm.config.snippets.first?.expansion == "shamir@example.com")
        }

        // Delete & Undo history item via UndoManager.
        let item = DictationHistoryItem(
            rawTranscript: "hello world",
            cleanedText: "Hello world.",
            provider: .applePrivateCloud,
            model: "Apple Private Cloud",
            transcriptionMs: 40,
            cleanupMs: 60
        )
        store.appendHistory(item)
        vm.refreshHistory()
        #expect(vm.history.count == 1)
        vm.deleteHistoryItem(item)
        #expect(vm.history.isEmpty)
        undoManager.undo()
        #expect(vm.history.count == 1)
        #expect(vm.history.first?.id == item.id)
    }

    @Test("AppViewModel tracks OpenAI BYOK readiness, key save/validate/remove, and setup completion")
    func appViewModelOpenAIKeyLifecycle() async {
        let suite = "test.cleardictation.appvm.openai.\(UUID().uuidString)"
        let store = DictationSettingsStore(suiteName: suite)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let service = "wehbellc.ClearDictation.appvm.tests.\(UUID().uuidString)"
        let keychain = SharedKeychain(service: service)
        defer { try? keychain.deleteOpenAIAPIKey() }

        var cfg = DictationConfig.default
        cfg.provider = .openAIFast
        store.saveConfig(cfg)

        let vm = AppViewModel(
            settingsStore: store,
            keychain: keychain,
            openAIKeyValidator: { key in
                if key == "sk-valid-key" { return }
                throw OpenAIClientError.invalidAPIKey
            },
            micPermission: .granted,
            isKeyboardEnabled: true,
            pccAvailability: .deviceNotEligible,
            cohereInstalledChecker: { true }
        )

        // OpenAI BYOK is supported even on non-Apple-Intelligence devices, and waits for an API key.
        #expect(vm.isAppleCleanupSupported == true)
        #expect(vm.hasOpenAIAPIKey == false)
        #expect(vm.isCleanupReady == false)
        #expect(vm.needsCleanupAttention == true)
        #expect(vm.isSetupComplete == false)

        // Invalid draft fails validation without persisting a key.
        let invalidResult = await vm.validateOpenAIAPIKey(draft: "sk-bad-key")
        #expect(invalidResult == false)
        #expect(vm.hasOpenAIAPIKey == false)
        if case .failed(let message) = vm.openAIKeyValidationState {
            #expect(message.contains("API key"))
        } else {
            Issue.record("Expected failed validation state")
        }

        // Valid draft passes validation, persists automatically, and completes setup.
        let validResult = await vm.validateOpenAIAPIKey(draft: "sk-valid-key")
        #expect(validResult == true)
        #expect(vm.hasOpenAIAPIKey == true)
        #expect(vm.openAIKeyValidationState == .valid)
        #expect(vm.isCleanupReady == true)
        #expect(vm.needsCleanupAttention == false)
        #expect(vm.isSetupComplete == true)
        #expect(keychain.loadOpenAIAPIKey() == "sk-valid-key")

        // Removing key clears Keychain and resets readiness cleanly.
        vm.removeOpenAIAPIKey()
        #expect(vm.hasOpenAIAPIKey == false)
        #expect(vm.openAIKeyValidationState == .idle)
        #expect(vm.isCleanupReady == false)
    }

    @Test("A key saved or removed during validation is not overwritten when validation finishes")
    func staleOpenAIKeyValidationIsIgnored() async {
        let suite = "test.cleardictation.appvm.openai.stale.\(UUID().uuidString)"
        let store = DictationSettingsStore(suiteName: suite)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let keychain = SharedKeychain(service: "wehbellc.ClearDictation.appvm.tests.\(UUID().uuidString)")
        defer { try? keychain.deleteOpenAIAPIKey() }

        let (started, startedContinuation) = AsyncStream.makeStream(of: Void.self)
        let (release, releaseContinuation) = AsyncStream.makeStream(of: Void.self)
        let vm = AppViewModel(
            settingsStore: store,
            keychain: keychain,
            openAIKeyValidator: { _ in
                startedContinuation.yield()
                // Ignore cancellation, like a request whose response already arrived.
                await Task.detached { for await _ in release { break } }.value
            },
            micPermission: .granted,
            isKeyboardEnabled: true
        )

        let validation = Task { await vm.validateOpenAIAPIKey(draft: "sk-old") }
        for await _ in started { break }
        #expect(vm.saveOpenAIAPIKey("sk-new"))
        releaseContinuation.yield()
        #expect(await validation.value == false)
        #expect(keychain.loadOpenAIAPIKey() == "sk-new")
        #expect(vm.openAIKeyValidationState == .idle)
    }

    @Test("SharedKeychain saves, trims, overwrites, clears on blank, and deletes OpenAI API keys in iOS app host")
    func sharedKeychainLifecycleInAppHost() throws {
        let service = "wehbellc.ClearDictation.ios.tests.\(UUID().uuidString)"
        let keychain = SharedKeychain(service: service)
        defer { try? keychain.deleteOpenAIAPIKey() }

        #expect(keychain.loadOpenAIAPIKey() == nil)
        #expect(keychain.hasOpenAIAPIKey() == false)

        try keychain.saveOpenAIAPIKey("  sk-ios-first\n ")
        #expect(keychain.hasOpenAIAPIKey() == true)
        #expect(keychain.loadOpenAIAPIKey() == "sk-ios-first")

        try keychain.saveOpenAIAPIKey("sk-ios-second")
        #expect(keychain.loadOpenAIAPIKey() == "sk-ios-second")

        try keychain.saveOpenAIAPIKey("   \t ")
        #expect(keychain.loadOpenAIAPIKey() == nil)
        #expect(keychain.hasOpenAIAPIKey() == false)

        try keychain.saveOpenAIAPIKey("sk-ios-third")
        try keychain.deleteOpenAIAPIKey()
        #expect(keychain.loadOpenAIAPIKey() == nil)
        try keychain.deleteOpenAIAPIKey()
        #expect(keychain.hasOpenAIAPIKey() == false)
    }

    @Test("AppViewModel 3-way merge preserves keyboard cleanup toggle, resolves stale Home style picks, and supports Settings active provider selection")
    func appViewModelThreeWayMergeAndSettingsControls() {
        let suite = "test.cleardictation.cleanup.merge.\(UUID().uuidString)"
        let store = DictationSettingsStore(suiteName: suite)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var initial = DictationConfig.default
        initial.provider = .openAIFast
        initial.style = .naturalClean
        initial.hapticsEnabled = false
        store.saveConfig(initial)

        let appVM = AppViewModel(
            settingsStore: store,
            micPermission: .granted,
            isKeyboardEnabled: true,
            pccAvailability: .available(approachingLimit: false)
        )

        // 1. Keyboard flips cleanup Off on disk while companion app edits Dictionary -> preserves (.off, .openAIFast).
        var diskConfig = store.loadConfig()
        diskConfig.setCleanupEnabled(false)
        store.saveConfig(diskConfig)

        appVM.upsertVocabularyTerm(in: .general, term: "Cohere", rule: "AI company")
        let afterDictSave = store.loadConfig()
        #expect(afterDictSave.provider == .off)
        #expect(afterDictSave.lastActiveProvider == .openAIFast)
        #expect(afterDictSave.vocabulary["Cohere"] == "AI company")

        // 2. Stale in-memory AppViewModel case: keyboard flips cleanup Off on disk while app still thinks it's On,
        //    then user picks Concise on Home -> must enable cleanup with OpenAI Fast instead of merging .off back in!
        appVM.setCleanupEnabled(true)
        #expect(appVM.config.provider == .openAIFast)
        var keyboardTurnedOff = store.loadConfig()
        keyboardTurnedOff.setCleanupEnabled(false)
        store.saveConfig(keyboardTurnedOff)

        appVM.selectStyle(.conciseChat)
        #expect(appVM.config.provider == .openAIFast)
        #expect(appVM.config.style == .conciseChat)
        #expect(store.loadConfig().provider == .openAIFast)
        #expect(store.loadConfig().style == .conciseChat)

        // 3. Settings Cleanup switch off + changing Provider updates lastActiveProvider without flipping switch back on.
        appVM.setCleanupEnabled(false)
        #expect(appVM.config.provider == .off)
        #expect(appVM.config.lastActiveProvider == .openAIFast)

        appVM.selectActiveProvider(.localCleanup)
        #expect(appVM.config.provider == .off)
        #expect(appVM.config.lastActiveProvider == .localCleanup)
        #expect(store.loadConfig().provider == .off)
        #expect(store.loadConfig().lastActiveProvider == .localCleanup)

        // Turning Settings Cleanup switch back on restores the updated remembered provider (.localCleanup).
        appVM.setCleanupEnabled(true)
        #expect(appVM.config.provider == .localCleanup)
        #expect(store.loadConfig().provider == .localCleanup)

        // Changing Provider while Cleanup is On updates provider immediately.
        appVM.selectActiveProvider(.applePrivateCloud)
        #expect(appVM.config.provider == .applePrivateCloud)
        #expect(appVM.config.lastActiveProvider == .applePrivateCloud)
        #expect(store.loadConfig().provider == .applePrivateCloud)
    }

    @Test("AppViewModel tracks Clear Local readiness and remembers localCleanup across toggle")
    func appViewModelLocalCleanupReadiness() {
        let suiteName = "cleardictation.test.localcleanup.appvm.\(UUID().uuidString)"
        let store = DictationSettingsStore(suiteName: suiteName)
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        var initial = DictationConfig.default
        initial.provider = .localCleanup
        store.saveConfig(initial)

        let notInstalledVM = AppViewModel(
            settingsStore: store,
            micPermission: .granted,
            isKeyboardEnabled: true,
            pccAvailability: .deviceNotEligible,
            localCleanupInstalledChecker: { false }
        )
        #expect(notInstalledVM.config.provider == .localCleanup)
        #expect(notInstalledVM.isCleanupReady == false)

        let installedVM = AppViewModel(
            settingsStore: store,
            micPermission: .granted,
            isKeyboardEnabled: true,
            pccAvailability: .deviceNotEligible,
            localCleanupInstalledChecker: { true }
        )
        #expect(installedVM.isCleanupReady == LocalCleanupModelStore.isKeyboardEligible())

        installedVM.setCleanupEnabled(false)
        #expect(installedVM.config.provider == .off)
        #expect(installedVM.config.lastActiveProvider == .localCleanup)

        installedVM.setCleanupEnabled(true)
        #expect(installedVM.config.provider == .localCleanup)
    }

    @Test("AppViewModel refreshes Private Cloud availability when switching back to Apple Private Cloud")
    func appViewModelRefreshesPCCAvailabilityOnProviderSelect() {
        let suiteName = "cleardictation.test.pccrefresh.appvm.\(UUID().uuidString)"
        let store = DictationSettingsStore(suiteName: suiteName)
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        var initial = DictationConfig.default
        initial.provider = .localCleanup
        initial.hapticsEnabled = false
        store.saveConfig(initial)

        let state = OSAllocatedUnfairLock<ApplePrivateCloudAvailability>(
            initialState: .quotaLimitReached(resetDate: Date().addingTimeInterval(3_600))
        )
        let vm = AppViewModel(
            settingsStore: store,
            micPermission: .granted,
            isKeyboardEnabled: true,
            pccAvailabilityProvider: { state.withLock { $0 } }
        )

        #expect(vm.pccAvailability != .available(approachingLimit: false))

        // Quota clears while user was on Clear Local -> switching to Private Cloud refreshes immediately.
        state.withLock { $0 = .available(approachingLimit: false) }
        vm.selectActiveProvider(.applePrivateCloud)
        #expect(vm.config.provider == .applePrivateCloud)
        #expect(vm.pccAvailability == .available(approachingLimit: false))

        // Turning cleanup off, then back on when PCC is remembered, also refreshes PCC availability.
        vm.setCleanupEnabled(false)
        state.withLock { $0 = .available(approachingLimit: true) }
        vm.setCleanupEnabled(true)
        #expect(vm.config.provider == .applePrivateCloud)
        #expect(vm.pccAvailability == .available(approachingLimit: true))
    }

    @Test("AppViewModel persists formatting toggles and Custom Instructions enable/clear state across cleanup off/on")
    func appViewModelWritingTogglesAndCustomInstructions() {
        let suiteName = "cleardictation.test.writing.appvm.\(UUID().uuidString)"
        let store = DictationSettingsStore(suiteName: suiteName)
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        let vm = AppViewModel(
            settingsStore: store,
            micPermission: .granted,
            isKeyboardEnabled: true,
            pccAvailability: .available(approachingLimit: false)
        )

        #expect(vm.config.numbersAsDigits == false)
        #expect(vm.config.useBulletPoints == false)
        #expect(vm.config.customInstructionsEnabled == false)
        #expect(vm.config.hasActiveCustomInstructions == false)

        vm.config.numbersAsDigits = true
        vm.config.useBulletPoints = true
        vm.config.customInstructionsEnabled = true
        vm.config.customInstructions = "Use British spelling"
        vm.saveConfig()

        let persisted = store.loadConfig()
        #expect(persisted.numbersAsDigits == true)
        #expect(persisted.useBulletPoints == true)
        #expect(persisted.customInstructionsEnabled == true)
        #expect(persisted.customInstructions == "Use British spelling")
        #expect(persisted.hasActiveCustomInstructions == true)

        // Turning off Custom Instructions preserves saved text while deactivating it.
        vm.config.customInstructionsEnabled = false
        vm.saveConfig()
        let disabledPersisted = store.loadConfig()
        #expect(disabledPersisted.customInstructionsEnabled == false)
        #expect(disabledPersisted.customInstructions == "Use British spelling")
        #expect(disabledPersisted.hasActiveCustomInstructions == false)

        // Turning cleanup off and back on keeps all Writing preferences intact.
        vm.setCleanupEnabled(false)
        vm.setCleanupEnabled(true)
        #expect(vm.config.numbersAsDigits == true)
        #expect(vm.config.useBulletPoints == true)
        #expect(vm.config.customInstructions == "Use British spelling")
        #expect(vm.config.customInstructionsEnabled == false)

        // Clearing custom instructions wipes text cleanly.
        vm.config.customInstructionsEnabled = true
        vm.clearCustomInstructions()
        #expect(vm.config.customInstructions.isEmpty)
        #expect(vm.config.hasActiveCustomInstructions == false)
        #expect(store.loadConfig().customInstructions.isEmpty)
    }

    @Test("AppViewModel mirrors Option 2 Clear Local language rules across Home, Settings, Apple Speech, and 3-way merge")
    func appViewModelClearLocalOption2Flows() {
        let suiteName = "cleardictation.test.clearlocal.option2.appvm.\(UUID().uuidString)"
        let store = DictationSettingsStore(suiteName: suiteName)
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        var initial = DictationConfig.default
        initial.transcriptionEngine = .cohereNano
        initial.provider = .applePrivateCloud
        initial.language = "auto"
        initial.style = .polishedEmail
        initial.hapticsEnabled = false
        store.saveConfig(initial)

        let vm = AppViewModel(
            settingsStore: store,
            micPermission: .granted,
            isKeyboardEnabled: true,
            pccAvailability: .available(approachingLimit: false),
            localCleanupInstalledChecker: { true }
        )

        // 1. Auto -> Clear Local resolves visibly to EN and remembers Auto for leaving Clear Local.
        #expect(vm.currentLanguage == .auto)
        #expect(vm.availableLanguages == [.auto, .english, .spanish])

        vm.selectProvider(.localCleanup)
        #expect(vm.config.provider == .localCleanup)
        #expect(vm.currentLanguage == .english)
        #expect(vm.availableLanguages == [.english, .spanish])
        #expect(vm.config.rememberedAutoLanguage == true)
        #expect(vm.effectiveCleanupState == .active(.localCleanup))

        vm.selectProvider(.applePrivateCloud)
        #expect(vm.currentLanguage == .auto)
        #expect(vm.availableLanguages == [.auto, .english, .spanish])
        #expect(vm.config.rememberedAutoLanguage == false)

        // 2. Explicit language selection while on Clear Local clears remembered Auto.
        vm.selectProvider(.localCleanup)
        #expect(vm.config.rememberedAutoLanguage == true)
        vm.selectLanguage(.english)
        #expect(vm.config.rememberedAutoLanguage == false)
        #expect(store.loadConfig().rememberedAutoLanguage == false)
        vm.selectProvider(.applePrivateCloud)
        #expect(vm.currentLanguage == .english)

        // 3. Spanish -> Clear Local preserves Spanish (never silently switches) and shows Speech only.
        vm.selectLanguage(.spanish)
        vm.selectProvider(.localCleanup)
        #expect(vm.currentLanguage == .spanish)
        #expect(vm.availableLanguages == [.english, .spanish])
        #expect(vm.effectiveCleanupState == .bypassedForLanguage(.localCleanup, .spanish))
        #expect(vm.config.needsLocalCleanupModel == false)

        // Same UI rules hold for Apple Speech + Clear Local (and turning cleanup off on Apple Speech keeps Auto hidden).
        vm.selectTranscriptionEngine(.appleSpeech)
        #expect(vm.availableLanguages == [.english, .spanish])
        #expect(vm.effectiveCleanupState == .bypassedForLanguage(.localCleanup, .spanish))
        vm.setCleanupEnabled(false)
        #expect(vm.availableLanguages == [.english, .spanish])
        vm.setCleanupEnabled(true)

        // Return to Cohere Nano to verify Clear Local's 3-language transitions on a multilingual speech engine.
        vm.selectTranscriptionEngine(.cohereNano)

        // 4. Switch to English from Speech only resumes Clear Local cleanup with saved style.
        vm.switchToEnglishAndResumeCleanup()
        #expect(vm.currentLanguage == .english)
        #expect(vm.config.style == .polishedEmail)
        #expect(vm.effectiveCleanupState == .active(.localCleanup))

        // 5. Clear Local + Spanish -> Off restores 3 languages on Cohere Nano and flags English switch before applying a style.
        vm.selectLanguage(.spanish)
        vm.setCleanupEnabled(false)
        #expect(vm.config.provider == .off)
        #expect(vm.currentLanguage == .spanish)
        #expect(vm.availableLanguages == [.auto, .english, .spanish])
        #expect(vm.effectiveCleanupState == .off)
        #expect(vm.config.requiresEnglishSwitchToEnableStyle == true)

        #expect(vm.switchToEnglishAndSelectStyle(.conciseChat) == true)
        #expect(vm.config.provider == .localCleanup)
        #expect(vm.currentLanguage == .english)
        #expect(vm.config.style == .conciseChat)
        #expect(vm.effectiveCleanupState == .active(.localCleanup))
        #expect(store.loadConfig().language == "en")
        #expect(store.loadConfig().provider == .localCleanup)
        #expect(store.loadConfig().style == .conciseChat)

        // 6. 3-way merge preserves keyboard-cleared rememberedAutoLanguage when app saves an unrelated change.
        vm.selectProvider(.applePrivateCloud)
        vm.selectLanguage(.auto)
        vm.selectProvider(.localCleanup)
        #expect(vm.config.rememberedAutoLanguage == true)

        var keyboardEdited = store.loadConfig()
        keyboardEdited.applyLanguageSelection(.english)
        store.saveConfig(keyboardEdited)

        vm.config.numbersAsDigits = true
        vm.saveConfig()
        #expect(vm.config.rememberedAutoLanguage == false)
        #expect(store.loadConfig().rememberedAutoLanguage == false)
    }

    @Test("Apple Speech hides Auto in AppViewModel and restores remembered Auto on Cohere Nano")
    func appleSpeechHidesAutoInAppViewModel() {
        let suiteName = "cleardictation.test.applespeech.auto.\(UUID().uuidString)"
        let store = DictationSettingsStore(suiteName: suiteName)
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        // 1. AppViewModel hides Auto when switching Cohere Nano (Auto) -> Apple Speech and restores Auto when switching back.
        var cohereAuto = DictationConfig.default
        cohereAuto.transcriptionEngine = .cohereNano
        cohereAuto.provider = .applePrivateCloud
        cohereAuto.language = "auto"
        cohereAuto.hapticsEnabled = false
        store.saveConfig(cohereAuto)

        let appVM = AppViewModel(
            settingsStore: store,
            micPermission: .granted,
            isKeyboardEnabled: true,
            pccAvailability: .available(approachingLimit: false),
            localCleanupInstalledChecker: { true }
        )
        #expect(appVM.currentLanguage == .auto)
        #expect(appVM.availableLanguages == [.auto, .english, .spanish])

        appVM.selectTranscriptionEngine(.appleSpeech)
        #expect(appVM.currentLanguage == .english)
        #expect(appVM.availableLanguages == [.english, .spanish])
        #expect(appVM.config.rememberedAutoLanguage == true)
        #expect(store.loadConfig().language == "en")
        #expect(store.loadConfig().rememberedAutoLanguage == true)

        appVM.selectTranscriptionEngine(.cohereNano)
        #expect(appVM.currentLanguage == .auto)
        #expect(appVM.availableLanguages == [.auto, .english, .spanish])
        #expect(appVM.config.rememberedAutoLanguage == false)

        // 2. Explicit keyboard language selection while on Apple Speech prevents AppViewModel from restoring Auto on switch back.
        appVM.selectTranscriptionEngine(.appleSpeech)
        #expect(appVM.config.rememberedAutoLanguage == true)

        var keyboardChoseEnglish = store.loadConfig()
        keyboardChoseEnglish.applyLanguageSelection(.english)
        store.saveConfig(keyboardChoseEnglish)

        appVM.selectTranscriptionEngine(.cohereNano)
        #expect(appVM.currentLanguage == .english)
        #expect(appVM.config.rememberedAutoLanguage == false)
        #expect(store.loadConfig().language == "en")

        // 3. If keyboard switched to Auto on disk while app was on English, switching app to Apple Speech never persists Auto.
        var keyboardChoseAuto = store.loadConfig()
        keyboardChoseAuto.applyLanguageSelection(.auto)
        store.saveConfig(keyboardChoseAuto)

        appVM.selectTranscriptionEngine(.appleSpeech)
        #expect(appVM.currentLanguage == .english)
        #expect(appVM.config.rememberedAutoLanguage == true)
        #expect(store.loadConfig().language == "en")
        #expect(store.loadConfig().rememberedAutoLanguage == true)

        // 4. An onboarding option switching to Apple Speech from Auto reconciles language cleanly.
        appVM.selectTranscriptionEngine(.cohereNano)
        #expect(appVM.currentLanguage == .auto)
        appVM.commitSetupOption(OnboardingSetupOption(
            kind: .applePrivateCloud, title: "Apple Private Cloud", subtitle: "", metadata: "", badge: nil,
            primaryActionTitle: "", speechEngine: .appleSpeech, cleanupProvider: .applePrivateCloud,
            requiresCohereDownload: false, requiresClearLocalDownload: false, requiresChatGPTSignIn: false
        ))
        #expect(appVM.config.transcriptionEngine == .appleSpeech)
        #expect(appVM.currentLanguage == .english)
        #expect(appVM.availableLanguages == [.english, .spanish])
        #expect(appVM.config.rememberedAutoLanguage == true)
    }

    @Test("AppViewModel reflects live iOS Full Access toggles on launch and refreshLiveState without prior keyboard open")
    func keyboardFullAccessLiveStatusRefresh() {
        let suiteName = "cleardictation.test.fullaccess.live.\(UUID().uuidString)"
        let store = DictationSettingsStore(suiteName: suiteName)
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        // 1. Fresh install: keyboard extension has never been opened (hasVerifiedKeyboardFullAccess == false).
        let liveFullAccess = OSAllocatedUnfairLock<Bool>(initialState: false)
        let vm = AppViewModel(
            settingsStore: store,
            micPermission: .granted,
            keyboardFullAccessProvider: { liveFullAccess.withLock { $0 } },
            pccAvailability: .available(approachingLimit: false)
        )
        #expect(store.hasVerifiedKeyboardFullAccess() == false)
        #expect(vm.isKeyboardEnabled == false)

        // Establish baseline after an initial refresh so simulator mic permission state is consistent.
        vm.refreshLiveState()
        let stepsWithoutFullAccess = vm.completedSetupSteps
        #expect(vm.isKeyboardEnabled == false)

        // 2. User enables Clear Dictation + Allow Full Access in iOS Settings and switches back
        //    without ever opening the keyboard extension -> step marks complete immediately.
        liveFullAccess.withLock { $0 = true }
        vm.refreshLiveState()
        #expect(store.hasVerifiedKeyboardFullAccess() == false)
        #expect(vm.isKeyboardEnabled == true)
        #expect(vm.completedSetupSteps == stepsWithoutFullAccess + 1)

        // 3. Even after the keyboard extension later records App Group verification, revoking
        //    Allow Full Access in iOS Settings clears the green checkmark on return.
        store.recordKeyboardFullAccessVerified()
        #expect(store.hasVerifiedKeyboardFullAccess() == true)
        liveFullAccess.withLock { $0 = false }
        vm.refreshLiveState()
        #expect(vm.isKeyboardEnabled == false)
        #expect(vm.completedSetupSteps == stepsWithoutFullAccess)

        // 4. Cold launch after Full Access was enabled in iOS Settings (e.g., iOS relaunching the app
        //    after toggling Allow Full Access) immediately reports isKeyboardEnabled == true.
        let freshStoreSuite = "cleardictation.test.fullaccess.cold.\(UUID().uuidString)"
        let freshStore = DictationSettingsStore(suiteName: freshStoreSuite)
        defer { UserDefaults(suiteName: freshStoreSuite)?.removePersistentDomain(forName: freshStoreSuite) }
        freshStore.setSetupChoiceConfirmed(true)

        let coldLaunchVM = AppViewModel(
            settingsStore: freshStore,
            micPermission: .granted,
            keyboardFullAccessProvider: { true },
            pccAvailability: .available(approachingLimit: false),
            cohereInstalledChecker: { true },
            localCleanupInstalledChecker: { true }
        )
        #expect(freshStore.hasVerifiedKeyboardFullAccess() == false)
        #expect(coldLaunchVM.isKeyboardEnabled == true)
        #expect(coldLaunchVM.isSetupComplete == true)

        // 5. Explicit boolean initializer override remains stable across refreshLiveState().
        let staticOverrideVM = AppViewModel(
            settingsStore: freshStore,
            micPermission: .granted,
            isKeyboardEnabled: true,
            pccAvailability: .available(approachingLimit: false)
        )
        staticOverrideVM.refreshLiveState()
        #expect(staticOverrideVM.isKeyboardEnabled == true)

        // 6. Production detector matches UIInputViewController().hasFullAccess directly.
        #expect(AppViewModel.detectKeyboardFullAccess() == UIInputViewController().hasFullAccess)
    }

    @Test("LocalCleanupDownloadManager resolves installed model directly to ready unless keyboard marked ANE unsupported")
    func localCleanupDownloadManagerResolvesInstalledModelDirectlyWithoutCompanionVerify() {
        let ready = LocalCleanupDownloadManager.resolvedStateForInstalledModel(
            bytesOnDisk: 1_400_000_000,
            isPlanMarkedUnsupported: false
        )
        #expect(ready == .ready(bytesOnDisk: 1_400_000_000))

        let unsupported = LocalCleanupDownloadManager.resolvedStateForInstalledModel(
            bytesOnDisk: 1_400_000_000,
            isPlanMarkedUnsupported: true
        )
        #expect(unsupported == .failed(LocalCleanupDownloadManager.aneVerificationFailedMessage))
    }

    @Test("Installed Clear Speech marked unsupported resolves to a failure, not a missing download")
    func clearSpeechInstalledStateResolution() {
        #expect(CohereNanoDownloadManager.resolvedStateForInstalledModel(
            bytesOnDisk: 390_000_000, isPlanMarkedUnsupported: false
        ) == .ready(bytesOnDisk: 390_000_000))
        #expect(CohereNanoDownloadManager.resolvedStateForInstalledModel(
            bytesOnDisk: 390_000_000, isPlanMarkedUnsupported: true
        ) == .failed(CohereNanoRuntimeError.neuralEngineUnavailable.localizedDescription))
    }

    @Test("A transfer cancelled by iOS is resumable")
    func systemCancelledTransferIsInterrupted() {
        for error in [URLError(.cancelled), CancellationError()] as [Error] {
            #expect(BackgroundModelDownloadService.mapToInstallerError(error, received: 40, expected: 100)
                == .interrupted(received: 40, expected: 100))
        }
    }

    @Test("AppViewModel restores onboarding sheet once after iOS Settings permission relaunch within TTL")
    func onboardingSheetRestoresAfterSettingsRelaunchWithinTTL() {
        let storeSuite = "cleardictation.test.onboarding.restore.store.\(UUID().uuidString)"
        let appSuite = "cleardictation.test.onboarding.restore.app.\(UUID().uuidString)"
        let store = DictationSettingsStore(suiteName: storeSuite)
        store.setSetupChoiceConfirmed(true)
        let appDefaults = UserDefaults(suiteName: appSuite)!
        defer {
            UserDefaults(suiteName: storeSuite)?.removePersistentDomain(forName: storeSuite)
            appDefaults.removePersistentDomain(forName: appSuite)
        }

        let t0 = Date(timeIntervalSinceReferenceDate: 100_000)

        // 1. User taps "Open iOS Settings" from OnboardingSheetView before iOS kills the app.
        let initialVM = AppViewModel(
            settingsStore: store,
            appDefaults: appDefaults,
            micPermission: .granted,
            keyboardFullAccessProvider: { false },
            pccAvailability: .available(approachingLimit: false),
            cohereInstalledChecker: { true },
            localCleanupInstalledChecker: { true },
            now: t0
        )
        initialVM.presentRestoredOnboardingIfNeeded()
        #expect(initialVM.activeRootSheet == nil)
        initialVM.markPendingOnboardingReturnFromSettings(now: t0)

        // 2. User enables Allow Full Access in iOS Settings -> iOS terminates & cold-relaunches app 12s later.
        let relaunchedVM = AppViewModel(
            settingsStore: store,
            appDefaults: appDefaults,
            micPermission: .granted,
            keyboardFullAccessProvider: { true },
            pccAvailability: .available(approachingLimit: false),
            cohereInstalledChecker: { true },
            localCleanupInstalledChecker: { true },
            now: t0.addingTimeInterval(12)
        )
        // Clearing on scenePhase == .active after init must NOT cancel the already-consumed cold restore.
        relaunchedVM.clearPendingOnboardingReturnFromSettings()
        relaunchedVM.presentRestoredOnboardingIfNeeded()
        #expect(relaunchedVM.isOnboardingPresented == true)
        #expect(relaunchedVM.isKeyboardEnabled == true)
        #expect(relaunchedVM.isSetupComplete == true)

        // 3. Consumption is strictly one-shot: subsequent cold launch does NOT reopen onboarding.
        let nextLaunchVM = AppViewModel(
            settingsStore: store,
            appDefaults: appDefaults,
            micPermission: .granted,
            keyboardFullAccessProvider: { true },
            pccAvailability: .available(approachingLimit: false),
            localCleanupInstalledChecker: { true },
            now: t0.addingTimeInterval(20)
        )
        nextLaunchVM.presentRestoredOnboardingIfNeeded()
        #expect(nextLaunchVM.activeRootSheet == nil)

        // 4. Stale markers older than the 5-minute TTL are ignored and cleared.
        nextLaunchVM.markPendingOnboardingReturnFromSettings(now: t0)
        let expiredVM = AppViewModel(
            settingsStore: store,
            appDefaults: appDefaults,
            micPermission: .granted,
            keyboardFullAccessProvider: { true },
            pccAvailability: .available(approachingLimit: false),
            localCleanupInstalledChecker: { true },
            now: t0.addingTimeInterval(AppViewModel.onboardingSettingsReturnTTL + 1)
        )
        expiredVM.presentRestoredOnboardingIfNeeded()
        #expect(expiredVM.activeRootSheet == nil)

        // 5. If the app was NOT terminated (returned live to foreground), clearing prevents a later relaunch restore.
        expiredVM.markPendingOnboardingReturnFromSettings(now: t0)
        expiredVM.clearPendingOnboardingReturnFromSettings()
        let afterLiveResumeVM = AppViewModel(
            settingsStore: store,
            appDefaults: appDefaults,
            micPermission: .granted,
            keyboardFullAccessProvider: { true },
            pccAvailability: .available(approachingLimit: false),
            localCleanupInstalledChecker: { true },
            now: t0.addingTimeInterval(5)
        )
        afterLiveResumeVM.presentRestoredOnboardingIfNeeded()
        #expect(afterLiveResumeVM.activeRootSheet == nil)

        // 6. Incoming deep links cancel a pending cold-launch onboarding restore.
        afterLiveResumeVM.markPendingOnboardingReturnFromSettings(now: t0)
        let deepLinkVM = AppViewModel(
            settingsStore: store,
            appDefaults: appDefaults,
            micPermission: .granted,
            keyboardFullAccessProvider: { true },
            pccAvailability: .available(approachingLimit: false),
            localCleanupInstalledChecker: { true },
            now: t0.addingTimeInterval(5)
        )
        deepLinkVM.handleDeepLink(URL(string: "cleardictation://settings")!)
        deepLinkVM.presentRestoredOnboardingIfNeeded()
        #expect(deepLinkVM.activeRootSheet == nil)
        #expect(deepLinkVM.navigationPath == [.settings])
    }

    @Test("AppViewModel refreshes live disk space on refreshLiveState and unlocks On-Device once storage is freed")
    func liveDiskSpaceRefreshUnlocksOnDevice() {
        let suite = "cleardictation.test.appvm.diskrefresh.\(UUID().uuidString)"
        let store = DictationSettingsStore(suiteName: suite, isCohereNanoInstalled: false, isClearLocalInstalled: false)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let freeSpace = OSAllocatedUnfairLock<Int64>(initialState: 2_000_000_000)
        let vm = AppViewModel(
            settingsStore: store,
            hardwareProfileProvider: {
                DeviceHardwareProfile(
                    physicalMemory: 8_000_000_000,
                    supportsApple9NeuralEngine: true,
                    isAppleIntelligenceHardwareEligible: true,
                    freeDiskSpaceBytes: freeSpace.withLock { $0 },
                    preferredLanguages: ["en-US"]
                )
            },
            micPermission: .granted,
            isKeyboardEnabled: true,
            pccAvailability: .available(approachingLimit: false),
            cohereInstalledChecker: { false },
            localCleanupInstalledChecker: { false }
        )

        // Initially low disk (< 3.45 GB): Apple Private Cloud is Recommended and On-Device is disabled.
        let lowPlan = vm.onboardingSetupPlan
        #expect(lowPlan.options.first?.kind == .applePrivateCloud)
        #expect(lowPlan.options.last?.kind == .onDevice)
        #expect(lowPlan.options.last?.isAvailable == false)

        // User frees up storage in iOS Settings and returns -> refreshLiveState immediately unlocks On-Device.
        freeSpace.withLock { $0 = 15_000_000_000 }
        vm.refreshLiveState()
        let unlockedPlan = vm.onboardingSetupPlan
        #expect(unlockedPlan.options.first?.kind == .onDevice)
        #expect(unlockedPlan.options.first?.isAvailable == true)
        #expect(unlockedPlan.options.first?.badge == "Recommended")
    }

    @Test("BackgroundModelDownloadService validates HTTP status/size, moves completed archives atomically, and persists resumeData and queue state")
    func backgroundModelDownloadServiceValidationAndPersistence() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("bg-dl-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let suite = "cleardictation.test.bgdownload.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let store = DictationSettingsStore(suiteName: suite)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let service = BackgroundModelDownloadService(defaults: defaults, settingsStore: store, modelsRoot: tempRoot)
        let dest = tempRoot.appendingPathComponent("model.zip.partial", isDirectory: false)

        // 1. Non-200 HTTP status is rejected without moving temp file.
        let badTemp = tempRoot.appendingPathComponent("tmp-503", isDirectory: false)
        try Data(repeating: 0xAA, count: 64).write(to: badTemp)
        let statusResult = BackgroundModelDownloadService.validateAndMoveDownloadedFile(
            from: badTemp,
            to: dest,
            httpStatusCode: 503,
            expectedBytes: 64
        )
        if case .failure(let err) = statusResult {
            #expect(err == .badStatus(503))
        } else {
            Issue.record("Expected badStatus(503), got \(statusResult)")
        }
        #expect(!fm.fileExists(atPath: dest.path))

        // 2. Tiny HTML 200 captive-portal response is rejected as unexpectedResponse.
        let captiveTemp = tempRoot.appendingPathComponent("tmp-captive", isDirectory: false)
        try Data("<html>Login</html>".utf8).write(to: captiveTemp)
        let captiveResult = BackgroundModelDownloadService.validateAndMoveDownloadedFile(
            from: captiveTemp,
            to: dest,
            httpStatusCode: 200,
            expectedBytes: 2_000_000
        )
        if case .failure(let err) = captiveResult {
            #expect(err == .unexpectedResponse)
        } else {
            Issue.record("Expected unexpectedResponse, got \(captiveResult)")
        }
        #expect(!fm.fileExists(atPath: dest.path))

        // 3. Valid HTTP 200 with exact expected byte length moves atomically to destination.
        let goodTemp = tempRoot.appendingPathComponent("tmp-good", isDirectory: false)
        let payload = Data(repeating: 0x5A, count: 128)
        try payload.write(to: goodTemp)
        let okResult = BackgroundModelDownloadService.validateAndMoveDownloadedFile(
            from: goodTemp,
            to: dest,
            httpStatusCode: 200,
            expectedBytes: 128
        )
        if case .failure(let err) = okResult {
            Issue.record("Expected success, got \(err)")
        }
        #expect(try Data(contentsOf: dest) == payload)

        // 4. Resume data + byte progress persist cleanly and clear on discard.
        #expect(service.hasResumableDownload(for: .cohereNano, destinationURL: tempRoot.appendingPathComponent("missing")) == false)
        service.saveResumeData(Data("plist-resume".utf8), bytesWritten: 120_000_000, for: .cohereNano)
        #expect(service.hasResumableDownload(for: .cohereNano, destinationURL: tempRoot.appendingPathComponent("missing")) == true)
        #expect(service.savedPartialBytes(for: .cohereNano, destinationURL: tempRoot.appendingPathComponent("missing")) == 120_000_000)
        service.discardResumeData(for: .cohereNano)
        #expect(service.hasResumableDownload(for: .cohereNano, destinationURL: tempRoot.appendingPathComponent("missing")) == false)
        #expect(service.savedPartialBytes(for: .cohereNano, destinationURL: tempRoot.appendingPathComponent("missing")) == 0)

        // 5. Persisted Clear Cleanup queue flag survives across service re-instantiation (background wakeup).
        #expect(service.isLocalCleanupQueuedAfterCohere == false)
        service.isLocalCleanupQueuedAfterCohere = true
        let relaunchedService = BackgroundModelDownloadService(defaults: defaults, settingsStore: store, modelsRoot: tempRoot)
        #expect(relaunchedService.isLocalCleanupQueuedAfterCohere == true)
        relaunchedService.isLocalCleanupQueuedAfterCohere = false
        #expect(service.isLocalCleanupQueuedAfterCohere == false)
    }
}

extension KeyboardViewModelTests {
    @Test("Dismissal or a document change during WAV drain prevents cursor capture and automatic insertion",
          arguments: [false, true])
    func interruptionDuringWAVDrain(changeDocument: Bool) async throws {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let capture = MockAudioCapture()
        let drain = AsyncStream<Void>.makeStream()
        defer { drain.continuation.finish() }
        capture.drain = drain.stream
        let proxy = MockTextProxy()
        proxy.documentContextBeforeInput = "Do not read"
        let pipeline = DictationPipeline { _, _, context, partial in
            #expect(context == nil)
            partial?("Recovered")
            return ("Recovered text.", nil)
        }
        let vm = KeyboardViewModel(
            settingsStore: store, pipeline: pipeline, webCapture: capture,
            localTranscriber: { _, _ in "recovered text" }, privateCloudPrewarmer: { _ in }
        )
        vm.bind(proxyProvider: { proxy }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        let host = UIView()
        vm.handleAppear(hostView: host, hasFullAccess: true, needsInputModeSwitchKey: false)
        vm.toggleHandsFreeLock()
        try #require(await waitUntil { vm.state.isRecording })
        vm.finishRecording()
        try #require(await waitUntil { capture.stopCalls == 1 })
        if changeDocument {
            proxy.documentIdentifier = UUID()
        } else {
            vm.handleDisappear()
            vm.handleAppear(hostView: host, hasFullAccess: true, needsInputModeSwitchKey: false)
        }
        drain.continuation.finish()
        try #require(await waitUntil { vm.heldDictation?.text == "Recovered text." })
        #expect(proxy.insertedTexts.isEmpty && proxy.deletedCount == 0)
        #expect(store.loadHeldDictation()?.text == "Recovered text.")
        #expect(!vm.canRetryLastCapture)
        let file = try #require(capture.lastWavURL)
        #expect(!FileManager.default.fileExists(atPath: file.path))

        // Recovery is explicit. Paste may intentionally target a different document.
        proxy.documentIdentifier = UUID()
        proxy.documentContextBeforeInput = "Note:"
        vm.insertHeldDictation()
        #expect(proxy.documentContextBeforeInput == "Note: Recovered text.")
        #expect(store.loadHeldDictation() == nil && vm.heldDictation == nil)
        #expect(vm.canUndoLastDictation)
        if changeDocument { proxy.documentIdentifier = UUID() }
        vm.undoLastDictation()
        #expect(proxy.documentContextBeforeInput == (changeDocument ? "Note: Recovered text." : "Note:"))
        #expect(!vm.canUndoLastDictation)
    }

    @Test("A briefly missing document identifier neither crashes nor loses the field", arguments: [false, true])
    func missingDocumentIdentifier(staysMissing: Bool) async throws {
        _ = MissingIdentifierProxy.installNullableGetter
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let capture = MockAudioCapture()
        let drain = AsyncStream.makeStream(of: Void.self)
        capture.drain = drain.stream
        let proxy = MissingIdentifierProxy()
        var config = store.loadConfig()
        config.provider = .applePrivateCloud
        store.saveConfig(config)
        let pipeline = DictationPipeline { _, _, _, _ in ("Recovered text.", nil) }
        let vm = KeyboardViewModel(
            settingsStore: store, pipeline: pipeline, webCapture: capture,
            localTranscriber: { _, _ in "recovered text" }, privateCloudPrewarmer: { _ in }
        )
        vm.bind(proxyProvider: { proxy }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: false)
        vm.toggleHandsFreeLock()
        try #require(await waitUntil { vm.state.isRecording })
        #expect(proxy.safeDocumentIdentifier == proxy.stableIdentifier as UUID)

        proxy.isIdentifierMissing = true
        #expect(proxy.safeDocumentIdentifier == nil)
        vm.handleTextDidChange()
        proxy.isIdentifierMissing = staysMissing
        vm.finishRecording()
        try #require(await waitUntil { capture.stopCalls == 1 })
        drain.continuation.finish()

        if staysMissing {
            try #require(await waitUntil { vm.heldDictation?.text == "Recovered text." })
            #expect(proxy.insertedTexts.isEmpty)
        } else {
            try #require(await waitUntil { proxy.documentContextBeforeInput == "Recovered text." })
            // Undo stays available across a brief gap.
            proxy.isIdentifierMissing = true
            vm.handleTextDidChange()
            proxy.isIdentifierMissing = false
            vm.undoLastDictation()
            #expect(proxy.documentContextBeforeInput == "")
        }
    }

    enum Interruption: Sendable, CaseIterable {
        case dismissed, changedThenDismissed, changedWithoutNotification, changedThenReturned, ownerReplaced
    }

    @Test("Stream rollback uses only the original field and an interrupted session always holds the full result",
          arguments: Interruption.allCases)
    func interruptedStreaming(_ interruption: Interruption) async throws {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let capture = MockAudioCapture()
        let proxy = MockTextProxy()
        let owner = KeyboardViewModel.SharedCacheOwnership()
        let release = AsyncStream<Void>.makeStream()
        defer { release.continuation.finish() }
        let pipeline = DictationPipeline { _, _, _, partial in
            partial?("Meet me")
            for await _ in release.stream {}
            partial?("Meet me there")
            return ("Meet me there tonight.", nil)
        }
        let vm = KeyboardViewModel(
            settingsStore: store, pipeline: pipeline, webCapture: capture,
            localTranscriber: { _, _ in "meet me there tonight" }, privateCloudPrewarmer: { _ in },
            sharedCacheOwnership: owner
        )
        vm.bind(proxyProvider: { proxy }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        let host = UIView()
        vm.handleAppear(hostView: host, hasFullAccess: true, needsInputModeSwitchKey: false)
        vm.toggleHandsFreeLock()
        try #require(await waitUntil { vm.state.isRecording })
        vm.finishRecording()
        try #require(await waitUntil { vm.hasStreamedPartialText })
        let original = proxy.documentIdentifier
        switch interruption {
        case .dismissed, .changedThenDismissed:
            if interruption == .changedThenDismissed { proxy.documentIdentifier = UUID() }
            vm.handleDisappear()
            vm.handleHostDidBecomeActive(hostView: host, hasFullAccess: true, needsInputModeSwitchKey: false)
        case .changedWithoutNotification:
            proxy.documentIdentifier = UUID()
        case .changedThenReturned:
            proxy.documentIdentifier = UUID()
            vm.handleTextDidChange()
            proxy.documentIdentifier = original
        case .ownerReplaced:
            _ = owner.claimNextToken()
        }
        release.continuation.finish()
        try #require(await waitUntil { vm.heldDictation != nil })
        #expect(vm.heldDictation?.text == "Meet me there tonight.")
        #expect(vm.state == .idle)
        #expect(!vm.hasStreamedPartialText && !vm.canUndoLastDictation)
        #expect(proxy.insertedTexts == ["Meet me"])
        #expect(proxy.deletedCount == (interruption == .dismissed ? "Meet me".count : 0))
        #expect(proxy.documentContextBeforeInput == (interruption == .dismissed ? "" : "Meet me"))
    }

    @Test("An invalid streaming result rolls back only on the original document", arguments: [false, true])
    func invalidStreamReset(changeDocument: Bool) async throws {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let proxy = MockTextProxy()
        let release = AsyncStream<Void>.makeStream()
        defer { release.continuation.finish() }
        let pipeline = DictationPipeline { _, _, _, partial in
            partial?("Unrelated prefix")
            for await _ in release.stream {}
            return ("Here's the cleaned transcript: Original text.", nil)
        }
        let vm = KeyboardViewModel(
            settingsStore: store, pipeline: pipeline, webCapture: MockAudioCapture(),
            localTranscriber: { _, _ in " original text " }, privateCloudPrewarmer: { _ in }
        )
        vm.bind(proxyProvider: { proxy }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: false)
        vm.toggleHandsFreeLock()
        try #require(await waitUntil { vm.state.isRecording })
        vm.finishRecording()
        try #require(await waitUntil { vm.hasStreamedPartialText })
        if changeDocument { proxy.documentIdentifier = UUID() }
        release.continuation.finish()
        try #require(await waitUntil { !vm.state.isProcessing })
        if changeDocument {
            #expect(vm.heldDictation?.text == "original text")
            #expect(proxy.deletedCount == 0 && proxy.documentContextBeforeInput == "Unrelated prefix")
        } else {
            #expect(vm.state == .inserted(.rawFallback))
            #expect(proxy.documentContextBeforeInput == "original text")
            vm.undoLastDictation()
            #expect(proxy.documentContextBeforeInput == "")
        }
    }

    @Test("Retryable failures after visibility or document loss immediately delete audio",
          arguments: [Interruption.dismissed, .changedThenDismissed, .changedWithoutNotification])
    func retryableFailureAfterInterruption(_ interruption: Interruption) async throws {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let capture = MockAudioCapture()
        let proxy = MockTextProxy()
        let release = AsyncStream<Void>.makeStream()
        defer { release.continuation.finish() }
        let vm = KeyboardViewModel(
            settingsStore: store, webCapture: capture,
            localTranscriber: { _, _ in
                for await _ in release.stream {}
                throw CohereNanoRuntimeError.lowMemoryHeadroom
            },
            privateCloudPrewarmer: { _ in }
        )
        vm.bind(proxyProvider: { proxy }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        let host = UIView()
        vm.handleAppear(hostView: host, hasFullAccess: true, needsInputModeSwitchKey: false)
        vm.toggleHandsFreeLock()
        try #require(await waitUntil { vm.state.isRecording })
        vm.finishRecording()
        try #require(await waitUntil { capture.lastWavURL != nil })
        let wav = try #require(capture.lastWavURL)
        #expect(FileManager.default.fileExists(atPath: wav.path))
        if interruption != .dismissed { proxy.documentIdentifier = UUID() }
        if interruption != .changedWithoutNotification { vm.handleDisappear() }
        if interruption == .changedThenDismissed {
            vm.handleAppear(hostView: host, hasFullAccess: true, needsInputModeSwitchKey: false)
        }
        release.continuation.finish()
        try #require(await waitUntil { vm.state == .idle })
        #expect(!vm.canRetryLastCapture)
        #expect(!FileManager.default.fileExists(atPath: wav.path))
        vm.retryLastDictation()
        #expect(vm.state == .idle)
        #expect(proxy.insertedTexts.isEmpty)
    }

    @Test("A visible Retry cannot reuse the WAV after a field switch", arguments: [false, true])
    func retryInAnotherDocument(notify: Bool) async throws {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let capture = MockAudioCapture()
        let proxy = MockTextProxy()
        let vm = KeyboardViewModel(
            settingsStore: store, webCapture: capture,
            localTranscriber: { _, _ in throw CohereNanoRuntimeError.lowMemoryHeadroom },
            privateCloudPrewarmer: { _ in }
        )
        vm.bind(proxyProvider: { proxy }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: false)
        vm.toggleHandsFreeLock()
        try #require(await waitUntil { vm.state.isRecording })
        vm.finishRecording()
        try #require(await waitUntil { vm.canRetryLastCapture && !vm.state.isProcessing })
        let wav = try #require(capture.lastWavURL)
        proxy.documentIdentifier = UUID()
        if notify { vm.handleTextDidChange() } else { vm.retryLastDictation() }
        #expect(!vm.canRetryLastCapture)
        #expect(vm.state == .idle)
        #expect(!FileManager.default.fileExists(atPath: wav.path))
    }

    @Test("Finished or detached streams ignore late partials, finalization and rollback")
    func lateStreamCallbacks() {
        let proxy = MockTextProxy()
        let session = KeyboardViewModel.StreamingInsertionSession(documentIdentifier: proxy.documentIdentifier)
        session.applyPartial("Hello", to: proxy)
        #expect(session.finalize(with: "Hello!", on: proxy) == "Hello!")
        session.resetForFallback(on: proxy)
        session.rollback(on: proxy)
        session.applyPartial("Hello! Extra", to: proxy)
        #expect(proxy.documentContextBeforeInput == "Hello!")
        let delayed = KeyboardViewModel.StreamingInsertionSession(documentIdentifier: proxy.documentIdentifier)
        delayed.rollbackOnDisappear(on: proxy)
        #expect(delayed.finalize(with: "Late result", on: proxy) == nil)
        #expect(proxy.deletedCount == 0 && proxy.insertedTexts == ["Hello", "!"])
    }

    @Test("Warm start shows listening geometry for 150 ms, then loading until real audio arrives")
    func warmStartGraceTimeout() async throws {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let capture = MockAudioCapture()
        capture.autoFireLive = false
        let vm = KeyboardViewModel(settingsStore: store, webCapture: capture,
                                   localTranscriber: { _, _ in "" }, privateCloudPrewarmer: { _ in })
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)
        capture.isMicInStandby = true
        let start = ContinuousClock.now
        vm.beginHoldToTalk()
        vm.endHoldToTalk(at: Date.now.addingTimeInterval(0.1))
        #expect(vm.state == .connecting(locked: true))
        #expect(vm.isInWarmStartGrace && vm.showsListeningWaveform)
        try #require(await waitUntil { !vm.isInWarmStartGrace })
        #expect(start.duration(to: .now) >= .milliseconds(150))
        #expect(vm.state == .connecting(locked: true))
        #expect(!vm.showsListeningWaveform)
        capture.triggerLive()
        #expect(vm.state.isRecording && vm.showsListeningWaveform)
        vm.cancelActiveOperation()
    }

    @Test("Warm taps confirm only on live, cold taps retain touch and lock feedback",
          arguments: [false, true], [false, true])
    func tapFeedback(warm: Bool, releaseBeforeLive: Bool) async throws {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        var config = store.loadConfig()
        config.keepMicReady = .whileOpen
        config.hapticsEnabled = true
        config.provider = .off
        store.saveConfig(config)
        let capture = MockAudioCapture()
        capture.autoFireLive = false
        var impacts: [UIImpactFeedbackGenerator.FeedbackStyle] = []
        let vm = KeyboardViewModel(settingsStore: store, webCapture: capture,
                                   localTranscriber: { _, _ in "" }, impactHandler: { impacts.append($0) })
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)
        capture.isMicInStandby = warm
        vm.beginHoldToTalk()
        capture.isMicInStandby = false
        // Keep the simulated tap short even when other tests occupy the main actor.
        let releasedAt = Date.now.addingTimeInterval(0.1)
        #expect(vm.isInWarmStartGrace == warm)
        #expect(vm.showsListeningWaveform == warm)
        #expect(impacts == (warm ? [] : [.soft]))
        if releaseBeforeLive { vm.endHoldToTalk(at: releasedAt) }
        try #require(await waitUntil { capture.startCalls == 1 })
        #expect(vm.state == .connecting(locked: releaseBeforeLive))
        if warm { #expect(impacts.isEmpty) }
        capture.triggerLive()
        #expect(!vm.isInWarmStartGrace && vm.state.isRecording)
        if !releaseBeforeLive { vm.endHoldToTalk(at: releasedAt) }
        let cold: [UIImpactFeedbackGenerator.FeedbackStyle] = releaseBeforeLive
            ? [.soft, .medium, .rigid] : [.soft, .rigid, .medium]
        #expect(impacts == (warm ? [.rigid] : cold))
        vm.cancelActiveOperation()
    }

    @Test("Cancelled, dismissed, failed and torn-down starts clear the warm grace window")
    func warmStartGraceReset() async throws {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let capture = MockAudioCapture()
        capture.autoFireLive = false
        let vm = KeyboardViewModel(settingsStore: store, webCapture: capture,
                                   localTranscriber: { _, _ in "" }, privateCloudPrewarmer: { _ in })
        func start() {
            vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)
            capture.isMicInStandby = true
            vm.beginHoldToTalk()
            #expect(vm.isInWarmStartGrace)
        }
        start()
        vm.cancelActiveOperation()
        #expect(!vm.isInWarmStartGrace)
        start()
        vm.handleDisappear()
        #expect(!vm.isInWarmStartGrace)
        capture.startError = KeyboardWebCapture.CaptureError.startTimedOut
        start()
        try #require(await waitUntil { !vm.state.isConnecting })
        #expect(!vm.isInWarmStartGrace)
        capture.startError = nil
        start()
        vm.teardown()
        #expect(!vm.isInWarmStartGrace)
    }

    @Test("Each press checks installations once and catches removals since appearance")
    func readinessSnapshotPerPress() async throws {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        var config = store.loadConfig()
        config.transcriptionEngine = .cohereNano
        config.provider = .localCleanup
        config.language = "en"
        store.saveConfig(config)
        let checks = OSAllocatedUnfairLock(initialState: (speech: 0, cleanup: 0, installed: true))
        let capture = MockAudioCapture()
        let vm = KeyboardViewModel(
            settingsStore: store,
            hardwareProfile: DeviceHardwareProfile(
                physicalMemory: 8_000_000_000,
                supportsApple9NeuralEngine: true,
                isAppleIntelligenceHardwareEligible: true,
                freeDiskSpaceBytes: nil,
                preferredLanguages: ["en-US"]
            ),
            webCapture: capture,
            localTranscriber: { _, _ in "" },
            cohereModelInstalledChecker: {
                checks.withLock { $0.speech += 1 }
                return true
            },
            localCleanupModelInstalledChecker: {
                checks.withLock {
                    $0.cleanup += 1
                    return $0.installed
                }
            }
        )
        vm.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: true)
        checks.withLock { $0 = (0, 0, true) }
        vm.beginHoldToTalk()
        try #require(await waitUntil { vm.state.isRecording })
        #expect(checks.withLock { $0.speech == 1 && $0.cleanup == 1 })
        vm.cancelActiveOperation()
        checks.withLock { $0.installed = false }
        vm.toggleHandsFreeLock()
        #expect(checks.withLock { $0.speech == 2 && $0.cleanup == 2 })
        #expect(vm.setupIssue == .modelSetupRequired)
        #expect(!vm.state.isActiveCapture)
        #expect(capture.startCalls == 1)
    }

    @Test("Keep Mic Ready holds standby after dictation, cools down on timeout, and immediately drops on disappear")
    func keepMicReadyTimeoutAndDisappearLifecycle() async throws {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var cfg = store.loadConfig()
        cfg.keepMicReady = .twoMinutes
        store.saveConfig(cfg)

        let capture = MockAudioCapture()
        let proxy = MockTextProxy()
        let vm = KeyboardViewModel(
            settingsStore: store,
            webCapture: capture,
            localTranscriber: { _, _ in "testing hot mic" },
            privateCloudCleaner: { _, _ in "Testing hot mic." },
            privateCloudPrewarmer: { _ in },
            micStandbyTimeoutProvider: { duration in
                duration == .whileOpen ? nil : .milliseconds(120)
            }
        )
        vm.bind(proxyProvider: { proxy }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        let host = UIView()
        vm.handleAppear(hostView: host, hasFullAccess: true, needsInputModeSwitchKey: false)

        // 1. Timed duration (2m -> 120 ms in test) keeps mic hot after dictation, then auto-cools.
        vm.toggleHandsFreeLock()
        try #require(await waitUntil { vm.state.isRecording })
        vm.finishRecording()
        try #require(await waitUntil {
            if case .inserted(.cleaned) = vm.state { return true }
            return false
        })
        #expect(capture.lastStopKeepMicReady == true)
        #expect(vm.isMicReadyHot == true)
        #expect(capture.isMicInStandby == true)

        try #require(await waitUntil(timeout: .seconds(2)) { !vm.isMicReadyHot && !capture.isMicInStandby })
        #expect(capture.releaseStandbyCalls >= 1)

        // 2. `.whileOpen` stays hot without timing out, then drops immediately on handleDisappear().
        cfg.keepMicReady = .whileOpen
        store.saveConfig(cfg)
        vm.handleAppear(hostView: host, hasFullAccess: true, needsInputModeSwitchKey: false)

        let releaseCountBefore = capture.releaseStandbyCalls
        vm.toggleHandsFreeLock()
        try #require(await waitUntil { vm.state.isRecording })
        vm.finishRecording()
        try #require(await waitUntil {
            if case .inserted(.cleaned) = vm.state { return true }
            return false
        })
        #expect(vm.isMicReadyHot == true)
        #expect(capture.isMicInStandby == true)
        try? await Task.sleep(for: .milliseconds(200))
        #expect(vm.isMicReadyHot == true)
        #expect(capture.releaseStandbyCalls == releaseCountBefore)

        vm.handleDisappear()
        #expect(vm.isMicReadyHot == false)
        #expect(capture.isMicInStandby == false)
        #expect(capture.releaseStandbyCalls > releaseCountBefore)

        // 3. `.off` never asks stopCapture to keep the mic hot.
        cfg.keepMicReady = .off
        store.saveConfig(cfg)
        vm.handleAppear(hostView: host, hasFullAccess: true, needsInputModeSwitchKey: false)
        vm.toggleHandsFreeLock()
        try #require(await waitUntil { vm.state.isRecording })
        vm.finishRecording()
        try #require(await waitUntil {
            if case .inserted(.cleaned) = vm.state { return true }
            return false
        })
        #expect(capture.lastStopKeepMicReady == false)
        #expect(vm.isMicReadyHot == false)
        #expect(capture.isMicInStandby == false)
    }

    @Test("Keep Mic Ready cools down immediately on memory warning or external standby end")
    func keepMicReadyMemoryWarningAndExternalEnd() async throws {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var cfg = store.loadConfig()
        cfg.keepMicReady = .whileOpen
        store.saveConfig(cfg)

        let capture = MockAudioCapture()
        let proxy = MockTextProxy()
        let vm = KeyboardViewModel(
            settingsStore: store,
            webCapture: capture,
            localTranscriber: { _, _ in "hello" },
            privateCloudCleaner: { _, _ in "Hello." },
            privateCloudPrewarmer: { _ in }
        )
        vm.bind(proxyProvider: { proxy }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        let host = UIView()
        vm.handleAppear(hostView: host, hasFullAccess: true, needsInputModeSwitchKey: false)

        // Memory warning releases standby immediately.
        vm.toggleHandsFreeLock()
        try #require(await waitUntil { vm.state.isRecording })
        vm.finishRecording()
        try #require(await waitUntil {
            if case .inserted(.cleaned) = vm.state { return true }
            return false
        })
        #expect(vm.isMicReadyHot == true)
        vm.handleMemoryWarning()
        #expect(vm.isMicReadyHot == false)
        #expect(capture.isMicInStandby == false)

        // External track end updates isMicReadyHot cleanly.
        vm.toggleHandsFreeLock()
        try #require(await waitUntil { vm.state.isRecording })
        vm.finishRecording()
        try #require(await waitUntil {
            if case .inserted(.cleaned) = vm.state { return true }
            return false
        })
        #expect(vm.isMicReadyHot == true)
        capture.isMicInStandby = false
        capture.onStandbyEnded?()
        #expect(vm.isMicReadyHot == false)
    }

    @Test("Cancelling during processing, memory warning mid-drain, or overlapping controller handoff releases standby mic")
    func keepMicReadyCancelMidProcessingDrainWarningAndHandoff() async throws {
        let (store, suite) = makeIsolatedStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var cfg = store.loadConfig()
        cfg.keepMicReady = .whileOpen
        store.saveConfig(cfg)

        let ownership = KeyboardViewModel.SharedCacheOwnership()
        let capture = MockAudioCapture()
        let proxy = MockTextProxy()
        let pipelineGate = AsyncStream<Void>.makeStream()
        let vmA = KeyboardViewModel(
            settingsStore: store,
            webCapture: capture,
            localTranscriber: { _, _ in
                for await _ in pipelineGate.stream {}
                return "hello"
            },
            privateCloudCleaner: { _, _ in "Hello." },
            privateCloudPrewarmer: { _ in },
            sharedCacheOwnership: ownership
        )
        vmA.bind(proxyProvider: { proxy }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        let hostA = UIView()
        vmA.handleAppear(hostView: hostA, hasFullAccess: true, needsInputModeSwitchKey: false)

        // 1. Cancel during processing releases the standby mic.
        vmA.toggleHandsFreeLock()
        try #require(await waitUntil { vmA.state.isRecording })
        vmA.finishRecording()
        try #require(await waitUntil { vmA.state == .transcribing && capture.isMicInStandby })
        vmA.cancelActiveOperation()
        #expect(vmA.state == .idle)
        #expect(vmA.isMicReadyHot == false)
        #expect(capture.isMicInStandby == false)
        pipelineGate.continuation.finish()

        // 2. Memory warning during stop drain prevents entering standby.
        let drainGate = AsyncStream<Void>.makeStream()
        capture.drain = drainGate.stream
        vmA.toggleHandsFreeLock()
        try #require(await waitUntil { vmA.state.isRecording })
        vmA.finishRecording()
        try #require(await waitUntil { capture.stopCalls == 2 })
        vmA.handleMemoryWarning()
        drainGate.continuation.finish()
        capture.drain = nil
        try #require(await waitUntil {
            if case .inserted(.cleaned) = vmA.state { return true }
            return false
        })
        #expect(vmA.isMicReadyHot == false)
        #expect(capture.isMicInStandby == false)

        // 3. Overlapping controller B appearing releases orphaned standby from controller A.
        vmA.toggleHandsFreeLock()
        try #require(await waitUntil { vmA.state.isRecording })
        vmA.finishRecording()
        try #require(await waitUntil { vmA.isMicReadyHot && capture.isMicInStandby })

        let vmB = KeyboardViewModel(
            settingsStore: store,
            webCapture: capture,
            localTranscriber: { _, _ in "hello" },
            privateCloudCleaner: { _, _ in "Hello." },
            privateCloudPrewarmer: { _ in },
            sharedCacheOwnership: ownership
        )
        vmB.bind(proxyProvider: { proxy }, advanceInputMode: {}, handleInputModeList: { _, _ in })
        vmB.handleAppear(hostView: UIView(), hasFullAccess: true, needsInputModeSwitchKey: false)
        #expect(capture.isMicInStandby == false)
        #expect(vmB.isMicReadyHot == false)
    }
}
