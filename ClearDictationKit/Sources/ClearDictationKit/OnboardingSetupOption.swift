import Foundation

/// A single selectable setup bundle shown in Onboarding Step 3 ("Choose Your Setup").
public struct OnboardingSetupOption: Equatable, Identifiable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case onDevice
        case cohereAppleCloud
        case applePrivateCloud
        case cohereChatGPT
        case chatGPT
        case speechOnly
    }

    public let kind: Kind
    public let title: String
    public let subtitle: String
    public let metadata: String
    public let badge: String?
    public let primaryActionTitle: String
    public let speechEngine: TranscriptionEngine
    public let cleanupProvider: CleanupProvider
    public let requiresCohereDownload: Bool
    public let requiresClearLocalDownload: Bool
    public let requiresChatGPTSignIn: Bool
    public let unavailableReason: String?

    public init(
        kind: Kind,
        title: String,
        subtitle: String,
        metadata: String,
        badge: String?,
        primaryActionTitle: String,
        speechEngine: TranscriptionEngine,
        cleanupProvider: CleanupProvider,
        requiresCohereDownload: Bool,
        requiresClearLocalDownload: Bool,
        requiresChatGPTSignIn: Bool,
        unavailableReason: String? = nil
    ) {
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.metadata = metadata
        self.badge = badge
        self.primaryActionTitle = primaryActionTitle
        self.speechEngine = speechEngine
        self.cleanupProvider = cleanupProvider
        self.requiresCohereDownload = requiresCohereDownload
        self.requiresClearLocalDownload = requiresClearLocalDownload
        self.requiresChatGPTSignIn = requiresChatGPTSignIn
        self.unavailableReason = unavailableReason
    }

    public var id: String { kind.rawValue }
    public var isAvailable: Bool { unavailableReason == nil }
    public var requiresAnyDownload: Bool { requiresCohereDownload || requiresClearLocalDownload }
}

/// Complete 2-option setup card specification resolved for a given device, language, disk, and
/// Apple Intelligence / ChatGPT state.
public struct OnboardingSetupPlan: Equatable, Sendable {
    public let options: [OnboardingSetupOption]
    public let defaultSelectionID: String
    public let footerNote: String?
    public let showsQuietSpeechOnlyLink: Bool
    public let moreOptionsLabel: String

    public init(
        options: [OnboardingSetupOption],
        defaultSelectionID: String,
        footerNote: String?,
        showsQuietSpeechOnlyLink: Bool,
        moreOptionsLabel: String
    ) {
        self.options = options
        self.defaultSelectionID = defaultSelectionID
        self.footerNote = footerNote
        self.showsQuietSpeechOnlyLink = showsQuietSpeechOnlyLink
        self.moreOptionsLabel = moreOptionsLabel
    }

    public var defaultOption: OnboardingSetupOption? {
        options.first { $0.id == defaultSelectionID } ?? options.first(where: \.isAvailable)
    }

    /// Resolves the unified 2-option Onboarding Step 3 plan across all supported hardware,
    /// locale, Apple Intelligence, and storage combinations.
    public static func resolve(
        hardware: DeviceHardwareProfile,
        language: DictationLanguage,
        pccAvailability: ApplePrivateCloudAvailability,
        isCohereInstalled: Bool,
        isClearLocalInstalled: Bool,
        isChatGPTConnected: Bool,
        isClearLocalDownloadConfigured: Bool = LocalCleanupModelStore.release.isDownloadConfigured
    ) -> OnboardingSetupPlan {
        let isPCCReady = hardware.supportsApplePrivateCloud && pccAvailability.isAvailable
        let canUseCohere = hardware.supportsCohereNano && (isCohereInstalled || hardware.hasDiskSpaceForCohereNano)
        let canUseBothLocalModels: Bool = {
            guard hardware.supportsCohereNano && hardware.supportsClearLocal && isClearLocalDownloadConfigured else {
                return false
            }
            if isCohereInstalled && isClearLocalInstalled { return true }
            if isCohereInstalled { return hardware.hasDiskSpaceForClearLocal }
            if isClearLocalInstalled { return hardware.hasDiskSpaceForCohereNano }
            return hardware.hasDiskSpaceForBothLocalModels
        }()

        // Case 6: Older iPhones (< 8 GB / pre-Apple9) — ChatGPT vs Speech Only.
        guard hardware.supportsCohereNano else {
            let chatGPT = makeChatGPTOption(
                badge: "Recommended",
                useCohereNano: false,
                isCohereInstalled: false,
                isChatGPTConnected: isChatGPTConnected
            )
            let speechOnly = makeSpeechOnlyOption(badge: nil)
            return OnboardingSetupPlan(
                options: [chatGPT, speechOnly],
                defaultSelectionID: chatGPT.id,
                footerNote: "On-device AI models require iPhone 15 Pro or newer.",
                showsQuietSpeechOnlyLink: false,
                moreOptionsLabel: "Use OpenAI API Key"
            )
        }

        // English on 8 GB+ iPhones.
        if language == .english {
            if canUseBothLocalModels {
                let onDevice = makeOnDeviceOption(
                    badge: "Recommended",
                    isCohereInstalled: isCohereInstalled,
                    isClearLocalInstalled: isClearLocalInstalled,
                    unavailableReason: nil
                )
                if isPCCReady {
                    // Case 1: 8 GB+ English, sufficient disk, Apple Intelligence ready.
                    let appleCloud = makeApplePrivateCloudOption(
                        badge: nil,
                        title: "Apple Private Cloud",
                        subtitle: "Start immediately. Apple cleans up your text online.",
                        metadata: "Apple Speech · No model download",
                        actionTitle: "Use Apple Private Cloud"
                    )
                    return OnboardingSetupPlan(
                        options: [onDevice, appleCloud],
                        defaultSelectionID: onDevice.id,
                        footerNote: nil,
                        showsQuietSpeechOnlyLink: false,
                        moreOptionsLabel: "More options"
                    )
                } else {
                    // Case 2: 8 GB+ English, sufficient disk, Apple Intelligence off / not ready.
                    let chatGPT = makeChatGPTOption(
                        badge: nil,
                        useCohereNano: false,
                        isCohereInstalled: false,
                        isChatGPTConnected: isChatGPTConnected
                    )
                    return OnboardingSetupPlan(
                        options: [onDevice, chatGPT],
                        defaultSelectionID: onDevice.id,
                        footerNote: nil,
                        showsQuietSpeechOnlyLink: true,
                        moreOptionsLabel: "More options"
                    )
                }
            } else {
                // Case 5: 8 GB+ English, low disk (or unconfigured Clear Local release).
                let primary: OnboardingSetupOption
                if isPCCReady {
                    primary = makeApplePrivateCloudOption(
                        badge: "Recommended",
                        title: "Apple Private Cloud",
                        subtitle: "Start immediately. Apple cleans up your text online.",
                        metadata: "Apple Speech · No model download",
                        actionTitle: "Use Apple Private Cloud"
                    )
                } else {
                    primary = makeChatGPTOption(
                        badge: "Recommended",
                        useCohereNano: false,
                        isCohereInstalled: false,
                        isChatGPTConnected: isChatGPTConnected
                    )
                }
                let neededBytes: Int64 = if isCohereInstalled {
                    LocalCleanupInstaller.freeSpaceNeeded
                } else if isClearLocalInstalled {
                    CohereNanoInstaller.freeSpaceNeeded
                } else {
                    DeviceHardwareProfile.combinedLocalModelsFreeSpaceNeeded
                }
                let reason = lowDiskReason(
                    neededBytes: neededBytes,
                    availableBytes: hardware.freeDiskSpaceBytes,
                    fallbackReason: isClearLocalDownloadConfigured
                        ? "Not enough free storage on this iPhone."
                        : "On-device cleanup download isn’t configured in this build."
                )
                let disabledOnDevice = makeOnDeviceOption(
                    badge: nil,
                    isCohereInstalled: isCohereInstalled,
                    isClearLocalInstalled: isClearLocalInstalled,
                    unavailableReason: reason
                )
                return OnboardingSetupPlan(
                    options: [primary, disabledOnDevice],
                    defaultSelectionID: primary.id,
                    footerNote: nil,
                    showsQuietSpeechOnlyLink: !isPCCReady,
                    moreOptionsLabel: "More options"
                )
            }
        }

        // Spanish or Auto on 8 GB+ iPhones (Clear Local is English-only).
        if isPCCReady {
            // Case 3: 8 GB+ Spanish/Auto, Apple Intelligence ready.
            if canUseCohere {
                let cohereCloud = makeCohereAppleCloudOption(
                    badge: "Recommended",
                    language: language,
                    isCohereInstalled: isCohereInstalled,
                    unavailableReason: nil
                )
                let appleBuiltIn = makeApplePrivateCloudOption(
                    badge: nil,
                    title: "Apple Built-In",
                    subtitle: "Start immediately with no model downloads. Single language at a time.",
                    metadata: "Apple Speech + Apple Private Cloud",
                    actionTitle: "Use Apple Built-In"
                )
                return OnboardingSetupPlan(
                    options: [cohereCloud, appleBuiltIn],
                    defaultSelectionID: cohereCloud.id,
                    footerNote: nil,
                    showsQuietSpeechOnlyLink: false,
                    moreOptionsLabel: "More options"
                )
            } else {
                let appleBuiltIn = makeApplePrivateCloudOption(
                    badge: "Recommended",
                    title: "Apple Built-In",
                    subtitle: "Start immediately with no model downloads. Single language at a time.",
                    metadata: "Apple Speech + Apple Private Cloud",
                    actionTitle: "Use Apple Built-In"
                )
                let disabledCohere = makeCohereAppleCloudOption(
                    badge: nil,
                    language: language,
                    isCohereInstalled: false,
                    unavailableReason: lowDiskReason(
                        neededBytes: CohereNanoInstaller.freeSpaceNeeded,
                        availableBytes: hardware.freeDiskSpaceBytes,
                        fallbackReason: "Not enough free storage on this iPhone."
                    )
                )
                return OnboardingSetupPlan(
                    options: [appleBuiltIn, disabledCohere],
                    defaultSelectionID: appleBuiltIn.id,
                    footerNote: nil,
                    showsQuietSpeechOnlyLink: false,
                    moreOptionsLabel: "More options"
                )
            }
        } else {
            // Case 4: 8 GB+ Spanish/Auto, Apple Intelligence off / not ready.
            let chatGPTPrimary = makeChatGPTOption(
                badge: "Recommended",
                useCohereNano: canUseCohere,
                isCohereInstalled: isCohereInstalled,
                isChatGPTConnected: isChatGPTConnected
            )
            let speechOnly = makeSpeechOnlyOption(badge: nil)
            return OnboardingSetupPlan(
                options: [chatGPTPrimary, speechOnly],
                defaultSelectionID: chatGPTPrimary.id,
                footerNote: nil,
                showsQuietSpeechOnlyLink: false,
                moreOptionsLabel: "More options"
            )
        }
    }

    // MARK: - Option Builders

    private static func makeOnDeviceOption(
        badge: String?,
        isCohereInstalled: Bool,
        isClearLocalInstalled: Bool,
        unavailableReason: String?
    ) -> OnboardingSetupOption {
        let needsCohere = !isCohereInstalled
        let needsClearLocal = !isClearLocalInstalled
        let pendingBytes = (needsCohere ? CohereNanoModelStore.release.bytes : 0)
            + (needsClearLocal ? LocalCleanupModelStore.release.bytes : 0)
        let sizeText = formatBytes(pendingBytes)
        let metadata = pendingBytes > 0
            ? "Clear Speech + Clear Cleanup · \(sizeText)"
            : "Clear Speech + Clear Cleanup · Ready"
        let actionTitle = pendingBytes > 0
            ? "Download & Set Up · \(sizeText)"
            : "Use On-Device"

        return OnboardingSetupOption(
            kind: .onDevice,
            title: "On-Device",
            subtitle: "Our fastest, most accurate English cleanup. Works offline with no daily limits.",
            metadata: metadata,
            badge: badge,
            primaryActionTitle: actionTitle,
            speechEngine: .cohereNano,
            cleanupProvider: .localCleanup,
            requiresCohereDownload: needsCohere,
            requiresClearLocalDownload: needsClearLocal,
            requiresChatGPTSignIn: false,
            unavailableReason: unavailableReason
        )
    }

    private static func makeCohereAppleCloudOption(
        badge: String?,
        language: DictationLanguage,
        isCohereInstalled: Bool,
        unavailableReason: String?
    ) -> OnboardingSetupOption {
        let needsCohere = !isCohereInstalled
        let sizeText = formatBytes(CohereNanoModelStore.release.bytes)
        let subtitle = language == .spanish
            ? "Higher Spanish accuracy and automatic bilingual switching. Apple cleans up text online."
            : "Higher speech accuracy and automatic English/Spanish switching."
        let metadata = needsCohere
            ? "Clear Speech (\(sizeText)) + Apple Private Cloud"
            : "Clear Speech + Apple Private Cloud · Ready"
        let actionTitle = needsCohere
            ? "Download & Set Up · \(sizeText)"
            : "Use Clear Speech + Apple Cloud"

        return OnboardingSetupOption(
            kind: .cohereAppleCloud,
            title: "Clear Speech + Apple Cloud",
            subtitle: subtitle,
            metadata: metadata,
            badge: badge,
            primaryActionTitle: actionTitle,
            speechEngine: .cohereNano,
            cleanupProvider: .applePrivateCloud,
            requiresCohereDownload: needsCohere,
            requiresClearLocalDownload: false,
            requiresChatGPTSignIn: false,
            unavailableReason: unavailableReason
        )
    }

    private static func makeApplePrivateCloudOption(
        badge: String?,
        title: String,
        subtitle: String,
        metadata: String,
        actionTitle: String
    ) -> OnboardingSetupOption {
        OnboardingSetupOption(
            kind: .applePrivateCloud,
            title: title,
            subtitle: subtitle,
            metadata: metadata,
            badge: badge,
            primaryActionTitle: actionTitle,
            speechEngine: .appleSpeech,
            cleanupProvider: .applePrivateCloud,
            requiresCohereDownload: false,
            requiresClearLocalDownload: false,
            requiresChatGPTSignIn: false
        )
    }

    private static func makeChatGPTOption(
        badge: String?,
        useCohereNano: Bool,
        isCohereInstalled: Bool,
        isChatGPTConnected: Bool
    ) -> OnboardingSetupOption {
        let needsCohere = useCohereNano && !isCohereInstalled
        let sizeText = formatBytes(CohereNanoModelStore.release.bytes)
        if useCohereNano {
            let metadata: String
            if needsCohere {
                metadata = isChatGPTConnected
                    ? "Clear Speech (\(sizeText)) + ChatGPT · Connected"
                    : "Clear Speech (\(sizeText)) + ChatGPT"
            } else {
                metadata = isChatGPTConnected
                    ? "Clear Speech + ChatGPT · Ready"
                    : "Clear Speech + ChatGPT"
            }
            let actionTitle: String
            if !isChatGPTConnected {
                actionTitle = "Continue with ChatGPT"
            } else if needsCohere {
                actionTitle = "Download & Set Up · \(sizeText)"
            } else {
                actionTitle = "Use Clear Speech + ChatGPT"
            }
            return OnboardingSetupOption(
                kind: .cohereChatGPT,
                title: "Clear Speech + ChatGPT",
                subtitle: "Higher speech accuracy with ChatGPT cleanup. Audio stays on your iPhone.",
                metadata: metadata,
                badge: badge,
                primaryActionTitle: actionTitle,
                speechEngine: .cohereNano,
                cleanupProvider: .chatGPT,
                requiresCohereDownload: needsCohere,
                requiresClearLocalDownload: false,
                requiresChatGPTSignIn: !isChatGPTConnected
            )
        } else {
            return OnboardingSetupOption(
                kind: .chatGPT,
                title: isChatGPTConnected ? "ChatGPT" : "Sign in with ChatGPT",
                subtitle: "AI text cleanup using your ChatGPT plan. Audio stays on your iPhone.",
                metadata: isChatGPTConnected
                    ? "Apple Speech + ChatGPT · Connected"
                    : "Apple Speech + ChatGPT · No download",
                badge: badge,
                primaryActionTitle: isChatGPTConnected ? "Use ChatGPT" : "Continue with ChatGPT",
                speechEngine: .appleSpeech,
                cleanupProvider: .chatGPT,
                requiresCohereDownload: false,
                requiresClearLocalDownload: false,
                requiresChatGPTSignIn: !isChatGPTConnected
            )
        }
    }

    private static func makeSpeechOnlyOption(badge: String?) -> OnboardingSetupOption {
        OnboardingSetupOption(
            kind: .speechOnly,
            title: "Speech Only",
            subtitle: "Transcribe your words without rewriting them. No account required.",
            metadata: "Apple Speech · Ready now",
            badge: badge,
            primaryActionTitle: "Use Speech Only",
            speechEngine: .appleSpeech,
            cleanupProvider: .off,
            requiresCohereDownload: false,
            requiresClearLocalDownload: false,
            requiresChatGPTSignIn: false
        )
    }

    private static func lowDiskReason(
        neededBytes: Int64,
        availableBytes: Int64?,
        fallbackReason: String
    ) -> String {
        guard let availableBytes else { return fallbackReason }
        return "Needs \(formatBytes(neededBytes)) free storage (\(formatBytes(availableBytes)) available)."
    }

    private static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }
}
