import Foundation
#if canImport(Metal)
import Metal
#endif

/// Snapshot of device hardware, storage, and locale capabilities used to pick safe fresh-install
/// defaults and surface accurate model recommendations across the companion app and keyboard.
public struct DeviceHardwareProfile: Equatable, Sendable {
    /// Minimum physical memory threshold for 8 GB+ iPhones (`iPhone 15 Pro` and newer).
    public static let minimum8GBClassMemory: UInt64 = CohereNanoModelStore.minimumKeyboardPhysicalMemory
    /// Minimum physical memory threshold for 12 GB+ iPhones (`iPhone 17 Pro`, `Air`, `18 Pro`, `Duo`).
    public static let minimum12GBClassMemory: UInt64 = 10_500_000_000
    /// Combined storage headroom required to install Cohere Nano (~440 MB settled) followed by
    /// Clear Local (~3.0 GB unpack/compile transient peak).
    public static let combinedLocalModelsFreeSpaceNeeded: Int64 =
        LocalCleanupInstaller.freeSpaceNeeded + 450_000_000

    public let physicalMemory: UInt64
    public let supportsApple9NeuralEngine: Bool
    public let isAppleIntelligenceHardwareEligible: Bool
    public let freeDiskSpaceBytes: Int64?
    public let preferredLanguages: [String]

    public init(
        physicalMemory: UInt64,
        supportsApple9NeuralEngine: Bool,
        isAppleIntelligenceHardwareEligible: Bool,
        freeDiskSpaceBytes: Int64? = nil,
        preferredLanguages: [String] = ["en-US"]
    ) {
        self.physicalMemory = physicalMemory
        self.supportsApple9NeuralEngine = supportsApple9NeuralEngine
        self.isAppleIntelligenceHardwareEligible = isAppleIntelligenceHardwareEligible
        self.freeDiskSpaceBytes = freeDiskSpaceBytes
        self.preferredLanguages = preferredLanguages
    }

    public struct SimulatedHardwareSpec: Equatable, Sendable {
        public let physicalMemory: UInt64
        public let supportsApple9NeuralEngine: Bool
        public let isAppleIntelligenceHardwareEligible: Bool

        public init(
            physicalMemory: UInt64,
            supportsApple9NeuralEngine: Bool,
            isAppleIntelligenceHardwareEligible: Bool
        ) {
            self.physicalMemory = physicalMemory
            self.supportsApple9NeuralEngine = supportsApple9NeuralEngine
            self.isAppleIntelligenceHardwareEligible = isAppleIntelligenceHardwareEligible
        }
    }

    /// Maps an iOS Simulator `SIMULATOR_MODEL_IDENTIFIER` (e.g. `"iPhone15,4"`, `"iPhone17,3"`,
    /// `"iPhone18,1"`, `"iPhone19,4"`) to its true iPhone RAM and silicon tier so simulators accurately
    /// exercise `< 8 GB`, `8 GB`, and `12 GB+` device behavior despite sharing the host Mac's RAM.
    public static func simulatedHardwareSpec(for modelIdentifier: String) -> SimulatedHardwareSpec? {
        let trimmed = modelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("iPhone") else { return nil }
        let suffix = trimmed.dropFirst("iPhone".count)
        let parts = suffix.split(separator: ",")
        guard parts.count == 2,
              let major = Int(parts[0]),
              let minor = Int(parts[1]) else {
            return nil
        }

        // iPhone 15 / 15 Plus (`iPhone15,4` / `15,5`), iPhone 14 series (`iPhone14,x` / `15,2-3`),
        // iPhone 13 / 12 / 11 / SE are all <= 6 GB RAM and <= Apple8 (non-Apple-Intelligence).
        if major <= 15 {
            let ram: UInt64 = major <= 13 ? 4_000_000_000 : 6_000_000_000
            return SimulatedHardwareSpec(
                physicalMemory: ram,
                supportsApple9NeuralEngine: false,
                isAppleIntelligenceHardwareEligible: false
            )
        }

        // iPhone 15 Pro (`iPhone16,x`) and iPhone 16 family (`iPhone17,x`): 8 GB, Apple9, AI eligible.
        if major == 16 || major == 17 {
            return SimulatedHardwareSpec(
                physicalMemory: 8_000_000_000,
                supportsApple9NeuralEngine: true,
                isAppleIntelligenceHardwareEligible: true
            )
        }

        // iPhone 17 family (`iPhone18,x`): 17 (`18,3`) and 17e (`18,5`) have 8 GB;
        // 17 Pro (`18,1`), 17 Pro Max (`18,2`), and Air (`18,4`) have 12 GB.
        if major == 18 {
            let ram: UInt64 = (minor == 3 || minor == 5) ? 8_000_000_000 : 12_000_000_000
            return SimulatedHardwareSpec(
                physicalMemory: ram,
                supportsApple9NeuralEngine: true,
                isAppleIntelligenceHardwareEligible: true
            )
        }

        // iPhone 18 / Duo (`iPhone19,x`) and future devices: 12 GB+, Apple11+, AI eligible.
        return SimulatedHardwareSpec(
            physicalMemory: 12_000_000_000,
            supportsApple9NeuralEngine: true,
            isAppleIntelligenceHardwareEligible: true
        )
    }

    private static let cachedPhysicalMemory: UInt64 = {
        #if targetEnvironment(simulator)
        if let modelID = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"],
           let spec = simulatedHardwareSpec(for: modelID) {
            return spec.physicalMemory
        }
        #endif
        return ProcessInfo.processInfo.physicalMemory
    }()

    private static let cachedSupportsApple9NeuralEngine: Bool = {
        #if targetEnvironment(simulator)
        if let modelID = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"],
           let spec = simulatedHardwareSpec(for: modelID) {
            return spec.supportsApple9NeuralEngine
        }
        return true
        #elseif os(iOS)
        #if canImport(Metal)
        if let device = MTLCreateSystemDefaultDevice() {
            return device.supportsFamily(.apple9)
        }
        #endif
        return cachedPhysicalMemory >= minimum8GBClassMemory
        #else
        return cachedPhysicalMemory >= minimum8GBClassMemory
        #endif
    }()

    private static let cachedAppleIntelligenceHardwareEligible: Bool = {
        #if targetEnvironment(simulator)
        if let modelID = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"],
           let spec = simulatedHardwareSpec(for: modelID) {
            return spec.isAppleIntelligenceHardwareEligible
        }
        return true
        #else
        guard cachedPhysicalMemory >= minimum8GBClassMemory,
              cachedSupportsApple9NeuralEngine else {
            return false
        }
        if ApplePrivateCloudCleaner.isHardwareIneligible()
            || AppleOnDeviceCleaner.availability() == .deviceNotEligible {
            return false
        }
        return true
        #endif
    }()

    /// Fast, zero-I/O, zero-XPC check for on-device Neural Engine model eligibility (8 GB+ & Apple9+).
    public static var isCurrentDeviceOnDeviceModelEligible: Bool {
        cachedPhysicalMemory >= minimum8GBClassMemory && cachedSupportsApple9NeuralEngine
    }

    public static func detectedPhysicalMemory() -> UInt64 {
        cachedPhysicalMemory
    }

    public static func detectedSupportsApple9NeuralEngine() -> Bool {
        cachedSupportsApple9NeuralEngine
    }

    public static func detectedAppleIntelligenceHardwareEligible() -> Bool {
        cachedAppleIntelligenceHardwareEligible
    }

    /// Cached hardware-only snapshot without touching disk space or locale (safe for hot paths
    /// and keyboard UI evaluation).
    public static func currentHardwareOnly() -> DeviceHardwareProfile {
        DeviceHardwareProfile(
            physicalMemory: cachedPhysicalMemory,
            supportsApple9NeuralEngine: cachedSupportsApple9NeuralEngine,
            isAppleIntelligenceHardwareEligible: cachedAppleIntelligenceHardwareEligible,
            freeDiskSpaceBytes: nil,
            preferredLanguages: []
        )
    }

    public static func current(
        freeDiskSpaceBytes: Int64? = CohereNanoModelStore.freeDiskSpaceBytes(),
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> DeviceHardwareProfile {
        DeviceHardwareProfile(
            physicalMemory: cachedPhysicalMemory,
            supportsApple9NeuralEngine: cachedSupportsApple9NeuralEngine,
            isAppleIntelligenceHardwareEligible: cachedAppleIntelligenceHardwareEligible,
            freeDiskSpaceBytes: freeDiskSpaceBytes,
            preferredLanguages: preferredLanguages
        )
    }

    // MARK: - Derived Capabilities

    public var hasMinimumOnDeviceRAM: Bool {
        physicalMemory >= Self.minimum8GBClassMemory
    }

    public var is12GBClass: Bool {
        physicalMemory >= Self.minimum12GBClassMemory
    }

    public var supportsCohereNano: Bool {
        hasMinimumOnDeviceRAM && supportsApple9NeuralEngine
    }

    public var supportsClearLocal: Bool {
        hasMinimumOnDeviceRAM && supportsApple9NeuralEngine
    }

    public var supportsApplePrivateCloud: Bool {
        isAppleIntelligenceHardwareEligible
    }

    public var supportsAppleOnDevice: Bool {
        isAppleIntelligenceHardwareEligible
    }

    public var supportsAnyOnDeviceOrAppleCleanup: Bool {
        supportsClearLocal || isAppleIntelligenceHardwareEligible
    }

    public var hasDiskSpaceForCohereNano: Bool {
        freeDiskSpaceBytes.map { $0 >= CohereNanoInstaller.freeSpaceNeeded } ?? true
    }

    public var hasDiskSpaceForClearLocal: Bool {
        freeDiskSpaceBytes.map { $0 >= LocalCleanupInstaller.freeSpaceNeeded } ?? true
    }

    public var hasDiskSpaceForBothLocalModels: Bool {
        freeDiskSpaceBytes.map { $0 >= Self.combinedLocalModelsFreeSpaceNeeded } ?? true
    }

    /// Resolves the best fresh-install dictation language from `Locale.preferredLanguages`.
    /// Spanish-primary devices start in Spanish; all other locales start in English.
    public var defaultLanguage: DictationLanguage {
        guard let primary = preferredLanguages.first?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !primary.isEmpty else {
            return .english
        }
        if primary == "es" || primary.hasPrefix("es-") || primary.hasPrefix("es_") {
            return .spanish
        }
        return .english
    }

    // MARK: - Hardware Support & Availability Copy

    public func isSpeechEngineSupported(_ engine: TranscriptionEngine) -> Bool {
        switch engine {
        case .cohereNano:
            supportsCohereNano
        case .appleSpeech:
            true
        }
    }

    public func speechEngineUnavailableReason(_ engine: TranscriptionEngine) -> String? {
        switch engine {
        case .cohereNano:
            supportsCohereNano ? nil : "Requires 8 GB of memory"
        case .appleSpeech:
            nil
        }
    }

    public func isCleanupProviderSupported(_ provider: CleanupProvider) -> Bool {
        switch provider {
        case .localCleanup:
            supportsClearLocal
        case .applePrivateCloud, .appleIntelligence:
            isAppleIntelligenceHardwareEligible
        case .chatGPT, .openAIFast, .openAIAudio, .geminiAudio, .off:
            true
        }
    }

    public func cleanupProviderUnavailableReason(_ provider: CleanupProvider) -> String? {
        switch provider {
        case .localCleanup:
            supportsClearLocal ? nil : "Requires 8 GB of memory"
        case .applePrivateCloud, .appleIntelligence:
            isAppleIntelligenceHardwareEligible ? nil : "Requires Apple Intelligence"
        case .chatGPT, .openAIFast, .openAIAudio, .geminiAudio, .off:
            nil
        }
    }

    // MARK: - Recommendations & Fresh-Install Defaults

    public var recommendedSpeechEngine: TranscriptionEngine {
        supportsCohereNano ? .cohereNano : .appleSpeech
    }

    public func recommendedCleanupProvider(for language: DictationLanguage) -> CleanupProvider {
        guard supportsAnyOnDeviceOrAppleCleanup else {
            return .off
        }
        switch language {
        case .english:
            if supportsClearLocal {
                return .localCleanup
            }
            return isAppleIntelligenceHardwareEligible ? .applePrivateCloud : .off
        case .spanish:
            return isAppleIntelligenceHardwareEligible ? .applePrivateCloud : .off
        case .auto:
            if isAppleIntelligenceHardwareEligible {
                return .applePrivateCloud
            }
            return supportsClearLocal ? .localCleanup : .off
        }
    }

    /// Computes the optimal fresh-install `DictationConfig` for this device, factoring in RAM/ANE
    /// eligibility, primary system language, Apple Intelligence eligibility, available storage,
    /// and whether local models are already installed on disk (so already-installed models are
    /// never downgraded if free space drops after download).
    public func recommendedFreshInstallConfig(
        isCohereNanoInstalled: Bool = false,
        isClearLocalInstalled: Bool = false
    ) -> DictationConfig {
        let language = defaultLanguage
        let speechEngine: TranscriptionEngine = (supportsCohereNano && (isCohereNanoInstalled || hasDiskSpaceForCohereNano))
            ? .cohereNano
            : .appleSpeech

        func hasDiskForClearLocal() -> Bool {
            if isClearLocalInstalled {
                return true
            }
            if speechEngine == .cohereNano && !isCohereNanoInstalled {
                return hasDiskSpaceForBothLocalModels
            }
            return hasDiskSpaceForClearLocal
        }

        let cleanupProvider: CleanupProvider
        switch language {
        case .english:
            if supportsClearLocal {
                if hasDiskForClearLocal() {
                    cleanupProvider = .localCleanup
                } else if isAppleIntelligenceHardwareEligible {
                    cleanupProvider = .applePrivateCloud
                } else {
                    cleanupProvider = .off
                }
            } else if isAppleIntelligenceHardwareEligible {
                cleanupProvider = .applePrivateCloud
            } else {
                cleanupProvider = .off
            }
        case .spanish:
            cleanupProvider = isAppleIntelligenceHardwareEligible ? .applePrivateCloud : .off
        case .auto:
            if isAppleIntelligenceHardwareEligible {
                cleanupProvider = .applePrivateCloud
            } else if supportsClearLocal {
                cleanupProvider = hasDiskForClearLocal() ? .localCleanup : .off
            } else {
                cleanupProvider = .off
            }
        }

        return DictationConfig(
            transcriptionEngine: speechEngine,
            provider: cleanupProvider,
            lastActiveProvider: cleanupProvider != .off ? cleanupProvider : nil,
            language: language.rawValue
        )
    }
}
