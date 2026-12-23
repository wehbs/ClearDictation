import Foundation
import os

public final class DictationSettingsStore: @unchecked Sendable {
    public static let shared = DictationSettingsStore()

    private enum StorageKey {
        static let config = "clearDictation.config.v1"
        static let configCorruptBackup = "clearDictation.config.v1.corruptBackup"
        static let history = "clearDictation.history.v1"
        static let heldDictation = "clearDictation.heldDictation.v1"
        static let keyboardVerifiedFullAccessAt = "clearDictation.keyboardVerifiedFullAccessAt.v1"
        static let cleanedLegacyGeminiKeychain = "clearDictation.cleanedLegacyGeminiKeychain.v1"
        static let hasConfirmedSetupChoice = "clearDictation.hasConfirmedSetupChoice.v1"
        static let activeModelDownloadUpdatedAt = "clearDictation.activeModelDownloadUpdatedAt.v1"
        static let backgroundModelDownloadStartedAt = "clearDictation.backgroundModelDownloadStartedAt.v1"
    }

    private static let maxHistoryItems = 100
    public static let defaultActiveModelDownloadTTL: TimeInterval = 20
    public static let defaultBackgroundModelDownloadTTL: TimeInterval = 2 * 60 * 60

    private let defaults: UserDefaults
    private let hardwareProfile: DeviceHardwareProfile
    private let isCohereNanoInstalled: Bool
    private let isClearLocalInstalled: Bool
    private let defaultConfig: DictationConfig
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let lock = OSAllocatedUnfairLock()

    public init(
        suiteName: String? = ClearDictationConstants.appGroupID,
        hardwareProfile: DeviceHardwareProfile = .current(),
        isCohereNanoInstalled: Bool? = nil,
        isClearLocalInstalled: Bool? = nil
    ) {
        if let suiteName, let suiteDefaults = UserDefaults(suiteName: suiteName) {
            self.defaults = suiteDefaults
        } else {
            self.defaults = .standard
        }
        self.hardwareProfile = hardwareProfile
        let isProductionSuite = suiteName == ClearDictationConstants.appGroupID
        let cohereInstalled = isCohereNanoInstalled ?? (isProductionSuite ? (CohereNanoModelStore.installed() != nil) : false)
        let clearLocalInstalled = isClearLocalInstalled ?? (isProductionSuite ? (LocalCleanupModelStore.installed() != nil) : false)
        self.isCohereNanoInstalled = cohereInstalled
        self.isClearLocalInstalled = clearLocalInstalled
        self.defaultConfig = hardwareProfile.recommendedFreshInstallConfig(
            isCohereNanoInstalled: cohereInstalled,
            isClearLocalInstalled: clearLocalInstalled
        )
    }

    public convenience init(
        suiteName: String? = ClearDictationConstants.appGroupID,
        isCohereNanoEligible: Bool
    ) {
        let profile = DeviceHardwareProfile(
            physicalMemory: isCohereNanoEligible ? 8_000_000_000 : 6_000_000_000,
            supportsApple9NeuralEngine: isCohereNanoEligible,
            isAppleIntelligenceHardwareEligible: isCohereNanoEligible,
            freeDiskSpaceBytes: nil,
            preferredLanguages: ["en-US"]
        )
        self.init(suiteName: suiteName, hardwareProfile: profile)
    }

    public func loadConfig() -> DictationConfig {
        lock.withLock {
            guard let data = defaults.data(forKey: StorageKey.config) else {
                return defaultConfig
            }
            if var decoded = try? decoder.decode(DictationConfig.self, from: data) {
                let needsHardwareCheck = !hardwareProfile.isCleanupProviderSupported(decoded.provider)
                    || !hardwareProfile.isCleanupProviderSupported(decoded.lastActiveProvider)
                    || !hardwareProfile.isSpeechEngineSupported(decoded.transcriptionEngine)
                if needsHardwareCheck,
                   let rawJSON = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    let rawProvider = rawJSON["provider"] as? String
                    let rawLastActive = rawJSON["lastActiveProvider"] as? String
                    let fromRemovedDirectAudio = rawProvider == "openAIAudio"
                        || rawProvider == "geminiAudio"
                        || rawLastActive == "openAIAudio"
                        || rawLastActive == "geminiAudio"

                    if fromRemovedDirectAudio && !hardwareProfile.isSpeechEngineSupported(decoded.transcriptionEngine) {
                        decoded.applyTranscriptionEngineChange(defaultConfig.transcriptionEngine)
                    }
                    if rawProvider == "geminiAudio" && !hardwareProfile.isCleanupProviderSupported(decoded.provider) {
                        decoded.applyProviderChange(migratedGeminiProvider(for: decoded.resolvedLanguage))
                    }
                    if rawLastActive == "geminiAudio" && !hardwareProfile.isCleanupProviderSupported(decoded.lastActiveProvider) {
                        let fallback = migratedGeminiProvider(for: decoded.resolvedLanguage)
                        if fallback != .off {
                            decoded.lastActiveProvider = fallback
                        }
                    }
                }
                return decoded
            }
            // Preserve the unreadable raw blob before falling back so unexpected corruption isn't silently lost.
            if defaults.data(forKey: StorageKey.configCorruptBackup) == nil {
                defaults.set(data, forKey: StorageKey.configCorruptBackup)
            }
            return defaultConfig
        }
    }

    public func saveConfig(_ config: DictationConfig) {
        lock.withLock {
            if let data = try? encoder.encode(config) {
                defaults.set(data, forKey: StorageKey.config)
            }
        }
    }

    /// Atomically persists `config` only if no config has been saved yet (locking in fresh-install
    /// defaults across companion app and keyboard extension without overwriting saved user choices).
    @discardableResult
    public func persistConfigIfUnset(_ config: DictationConfig) -> Bool {
        lock.withLock {
            guard defaults.data(forKey: StorageKey.config) == nil else { return false }
            if let data = try? encoder.encode(config) {
                defaults.set(data, forKey: StorageKey.config)
                return true
            }
            return false
        }
    }

    public func loadHistory() -> [DictationHistoryItem] {
        lock.withLock {
            loadHistoryUnlocked()
        }
    }

    public func appendHistory(_ item: DictationHistoryItem) {
        lock.withLock {
            var items = loadHistoryUnlocked()
            items.insert(item, at: 0)
            if items.count > Self.maxHistoryItems {
                items = Array(items.prefix(Self.maxHistoryItems))
            }
            if let data = try? encoder.encode(items) {
                defaults.set(data, forKey: StorageKey.history)
            }
        }
    }

    public func deleteHistoryItem(id: UUID) {
        lock.withLock {
            var items = loadHistoryUnlocked()
            let previousCount = items.count
            items.removeAll { $0.id == id }
            guard items.count != previousCount else { return }
            if let data = try? encoder.encode(items) {
                defaults.set(data, forKey: StorageKey.history)
            }
        }
    }

    public func restoreHistoryItem(_ item: DictationHistoryItem) {
        lock.withLock {
            var items = loadHistoryUnlocked()
            items.removeAll { $0.id == item.id }
            items.append(item)
            items.sort { $0.createdAt > $1.createdAt }
            if items.count > Self.maxHistoryItems {
                items = Array(items.prefix(Self.maxHistoryItems))
            }
            if let data = try? encoder.encode(items) {
                defaults.set(data, forKey: StorageKey.history)
            }
        }
    }

    public func clearHistory() {
        lock.withLock {
            defaults.removeObject(forKey: StorageKey.history)
        }
    }

    public func loadHeldDictation() -> HeldDictation? {
        lock.withLock {
            guard let data = defaults.data(forKey: StorageKey.heldDictation),
                  let decoded = try? decoder.decode(HeldDictation.self, from: data)
            else {
                return nil
            }
            return decoded
        }
    }

    @discardableResult
    public func saveHeldDictation(_ text: String) -> HeldDictation {
        lock.withLock {
            let held = HeldDictation(id: UUID(), text: text, createdAt: Date())
            if let data = try? encoder.encode(held) {
                defaults.set(data, forKey: StorageKey.heldDictation)
            }
            return held
        }
    }

    public func clearHeldDictation() {
        lock.withLock {
            defaults.removeObject(forKey: StorageKey.heldDictation)
        }
    }

    /// Records from the keyboard extension (when `hasFullAccess == true`) that the user has both
    /// enabled Clear Dictation in iOS Settings and granted Allow Full Access (App Group `1C8F.1`).
    public func recordKeyboardFullAccessVerified(at date: Date = Date()) {
        lock.withLock {
            defaults.set(date.timeIntervalSince1970, forKey: StorageKey.keyboardVerifiedFullAccessAt)
        }
    }

    /// True once the keyboard extension has opened with Allow Full Access enabled.
    public func hasVerifiedKeyboardFullAccess() -> Bool {
        lock.withLock {
            defaults.double(forKey: StorageKey.keyboardVerifiedFullAccessAt) > 0
        }
    }

    /// True once the user has explicitly confirmed their initial setup choice (or migrated from an
    /// existing installation that already persisted config, dictation history, or on-device models).
    /// Intentionally ignores `keyboardVerifiedFullAccessAt` alone so a fresh user who enables Full
    /// Access in Step 2 and switches straight to Messages still sees Step 3 gating.
    public func hasConfirmedSetupChoice() -> Bool {
        lock.withLock {
            if defaults.object(forKey: StorageKey.hasConfirmedSetupChoice) != nil {
                return defaults.bool(forKey: StorageKey.hasConfirmedSetupChoice)
            }
            if defaults.data(forKey: StorageKey.config) != nil
                || defaults.data(forKey: StorageKey.history) != nil
                || isCohereNanoInstalled
                || isClearLocalInstalled {
                return true
            }
            return false
        }
    }

    public func setSetupChoiceConfirmed(_ confirmed: Bool) {
        lock.withLock {
            defaults.set(confirmed, forKey: StorageKey.hasConfirmedSetupChoice)
        }
    }

    /// Lightweight heartbeat written by the companion app while on-device model downloads are in
    /// flight so the keyboard extension can distinguish active downloads from unstarted setup.
    public func recordActiveModelDownloadHeartbeat(at date: Date = Date()) {
        lock.withLock {
            defaults.set(date.timeIntervalSince1970, forKey: StorageKey.activeModelDownloadUpdatedAt)
        }
    }

    public func clearActiveModelDownloadHeartbeat() {
        lock.withLock {
            defaults.removeObject(forKey: StorageKey.activeModelDownloadUpdatedAt)
        }
    }

    /// Marks that `nsurlsessiond` is actively running a background model download so the keyboard
    /// extension continues showing `.modelsDownloading` even while the companion app is suspended.
    public func recordBackgroundModelDownloadActive(at date: Date = Date()) {
        lock.withLock {
            defaults.set(date.timeIntervalSince1970, forKey: StorageKey.backgroundModelDownloadStartedAt)
        }
    }

    public func clearBackgroundModelDownloadActive() {
        lock.withLock {
            defaults.removeObject(forKey: StorageKey.backgroundModelDownloadStartedAt)
        }
    }

    public func isModelDownloadActive(
        now: Date = Date(),
        ttl: TimeInterval = defaultActiveModelDownloadTTL,
        backgroundTTL: TimeInterval = defaultBackgroundModelDownloadTTL
    ) -> Bool {
        lock.withLock {
            let fgTimestamp = defaults.double(forKey: StorageKey.activeModelDownloadUpdatedAt)
            if fgTimestamp > 0 {
                let elapsed = now.timeIntervalSince1970 - fgTimestamp
                if elapsed >= -5 && elapsed <= ttl {
                    return true
                }
            }
            let bgTimestamp = defaults.double(forKey: StorageKey.backgroundModelDownloadStartedAt)
            if bgTimestamp > 0 {
                let elapsed = now.timeIntervalSince1970 - bgTimestamp
                if elapsed >= -5 && elapsed <= backgroundTTL {
                    return true
                }
            }
            return false
        }
    }

    /// One-shot upgrade cleanup that deletes any orphaned legacy Gemini API key from Keychain.
    public func cleanupLegacyGeminiKeychainIfNeeded(keychain: SharedKeychain = .shared) {
        let shouldClean = lock.withLock {
            !defaults.bool(forKey: StorageKey.cleanedLegacyGeminiKeychain)
        }
        guard shouldClean else { return }
        if keychain.deleteLegacyGeminiAPIKeyIfPresent() {
            lock.withLock {
                defaults.set(true, forKey: StorageKey.cleanedLegacyGeminiKeychain)
            }
        }
    }

    // MARK: - Private

    private func migratedGeminiProvider(for language: DictationLanguage) -> CleanupProvider {
        let recommended = hardwareProfile.recommendedCleanupProvider(for: language)
        if recommended == .localCleanup && !isClearLocalInstalled && !hardwareProfile.hasDiskSpaceForClearLocal {
            return hardwareProfile.isAppleIntelligenceHardwareEligible ? .applePrivateCloud : .off
        }
        return recommended
    }

    private func loadHistoryUnlocked() -> [DictationHistoryItem] {
        guard let data = defaults.data(forKey: StorageKey.history) else {
            return []
        }
        if let decoded = try? decoder.decode(LossyCodableArray<DictationHistoryItem>.self, from: data) {
            return decoded.elements
        }
        return []
    }
}
