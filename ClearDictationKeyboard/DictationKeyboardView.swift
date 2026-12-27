import ClearDictationKit
import SwiftUI
import UIKit

struct DictationKeyboardView: View {
    let viewModel: KeyboardViewModel

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .subheadline) private var scaledPairTitle: CGFloat = 14.5
    @ScaledMetric(relativeTo: .subheadline) private var scaledSingleTitle: CGFloat = 15
    @ScaledMetric(relativeTo: .caption) private var scaledDetail: CGFloat = 12
    @ScaledMetric(relativeTo: .body) private var scaledTimer: CGFloat = 18

    private var pairTitleSize: CGFloat { min(17, max(12.5, scaledPairTitle)) }
    private var singleTitleSize: CGFloat { min(20, max(13, scaledSingleTitle)) }
    private var detailSize: CGFloat { min(14, max(11, scaledDetail)) }
    private var timerSize: CGFloat { min(22, max(14, scaledTimer)) }
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var showStyleTray = false
    @State private var pendingStyleForEnglishSwitch: DictationStyle?
    @State private var isPressingDictate = false

    private static let standardTopBarHeight: CGFloat = 40
    private static let accessibilityTopBarHeight: CGFloat = 56
    private static let stageHeight: CGFloat = 44
    private static let doneWidth: CGFloat = 52

    private var isAccessibilityText: Bool {
        dynamicTypeSize.isAccessibilitySize
    }

    private var topBarHeight: CGFloat {
        isAccessibilityText ? Self.accessibilityTopBarHeight : Self.standardTopBarHeight
    }

    private var resolvedIsDark: Bool {
        switch viewModel.keyboardAppearance {
        case .dark:
            true
        case .light:
            false
        case .default:
            colorScheme == .dark
        @unknown default:
            colorScheme == .dark
        }
    }

    private var palette: KeyboardChromePalette {
        KeyboardChromePalette(
            isDark: resolvedIsDark,
            isHighContrast: colorSchemeContrast == .increased
        )
    }

    private var isStageActive: Bool {
        viewModel.state.isActiveCapture || viewModel.state.isProcessing
    }

    var body: some View {
        GeometryReader { proxy in
            let layout = KeyboardUtilityLayout.resolve(
                containerWidth: proxy.size.width,
                needsInputModeSwitchKey: viewModel.needsInputModeSwitchKey,
                isLandscape: viewModel.isLandscape
            )
            VStack(spacing: 0) {
                topBar(horizontalInset: layout.stageHorizontalInset)
                    .padding(.top, 4)

                Spacer(minLength: 4)

                primaryStage
                    .padding(.horizontal, layout.stageHorizontalInset)

                Spacer(minLength: 4)

                utilityRow(layout: layout)
                    .padding(.horizontal, layout.outerHorizontalInset)
                    .padding(.bottom, layout.bottomPadding)
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
        }
        .ignoresSafeArea(.container, edges: (viewModel.needsInputModeSwitchKey && !viewModel.isPadIdiom) ? .bottom : [])
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.clear)
        .environment(\.colorScheme, resolvedIsDark ? .dark : .light)
        .dynamicTypeSize(.small ... (isAccessibilityText ? .accessibility1 : .xxLarge))
        .onChange(of: viewModel.state) { _, newState in
            if showStyleTray && (newState.isActiveCapture || newState.isProcessing || isErrorState(newState)) {
                showStyleTray = false
            }
        }
        .onChange(of: viewModel.isTrackpadActive) { _, active in
            if active && showStyleTray {
                showStyleTray = false
            }
        }
        .onChange(of: viewModel.isBlockingForModelWarmup) { _, blocking in
            if blocking && showStyleTray {
                showStyleTray = false
            }
        }
        .onDisappear {
            showStyleTray = false
            isPressingDictate = false
            viewModel.endTrackpadCursorMode()
        }
    }

    private func isErrorState(_ state: KeyboardViewModel.DictationState) -> Bool {
        if case .error = state { return true }
        return false
    }

    // MARK: - Top Bar (40 pt status + inline Style chip tray)

    private func topBar(horizontalInset: CGFloat) -> some View {
        let p = palette
        let trayVisible = showStyleTray && viewModel.setupIssue == nil && !viewModel.isTrackpadActive
        return ZStack {
            if viewModel.isTrackpadActive {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.left")
                        .font(.caption2.weight(.semibold))
                        .accessibilityHidden(true)
                    Text("Move Cursor")
                        .font(.footnote.weight(.medium))
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .accessibilityHidden(true)
                }
                .foregroundStyle(p.textMuted)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.opacity)
            } else if trayVisible {
                styleTrayBar(palette: p, horizontalInset: horizontalInset)
                    .transition(.opacity)
            } else {
                defaultTopBar(palette: p, horizontalInset: horizontalInset)
                    .transition(.opacity)
            }
        }
        .frame(height: topBarHeight)
        .animation(reduceMotion ? .easeInOut(duration: 0.14) : .spring(duration: 0.24, bounce: 0), value: trayVisible)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: viewModel.isTrackpadActive)
    }

    private func defaultTopBar(palette p: KeyboardChromePalette, horizontalInset: CGFloat) -> some View {
        HStack(spacing: 4) {
            leadingStatus(palette: p)

            Spacer(minLength: 4)

            trailingActions(palette: p)
                .layoutPriority(1)
        }
        .padding(.horizontal, horizontalInset)
        .frame(height: topBarHeight)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.28), value: viewModel.isBlockingForModelWarmup)
    }

    @ViewBuilder
    private func leadingStatus(palette p: KeyboardChromePalette) -> some View {
        switch viewModel.state {
        case .idle:
            if let issue = viewModel.setupIssue {
                Button {
                    viewModel.openCompanionSettings()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: issue.systemImage)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(issue.isWarningIcon ? Color(uiColor: .systemOrange) : p.textMuted)
                            .accessibilityHidden(true)
                        Text(issue.badgeText)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(p.textBase)
                            .lineLimit(1)
                    }
                    .frame(minHeight: topBarHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(KeyboardPillButtonStyle())
            } else if let warmup = viewModel.activeModelWarmupPresentation {
                Text(warmup.topBarText)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(p.textMuted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .transition(.opacity)
            } else {
                languageSegmentedSwitch(palette: p, closesStyleTray: false)
                    .layoutPriority(2)
                    .transition(.opacity)
            }

        case .connecting:
            if !viewModel.isInWarmStartGrace {
                Text("Starting…")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(p.textMuted)
                    .lineLimit(1)
            }

        case .recording(let startedAt, let locked):
            TimelineView(.periodic(from: startedAt, by: 1.0)) { context in
                let elapsed = max(0, Int(context.date.timeIntervalSince(startedAt)))
                HStack(spacing: 6) {
                    Image(systemName: locked ? "lock.fill" : "mic.fill")
                        .font(.footnote)
                        .foregroundStyle(Color(uiColor: .systemRed))
                        .accessibilityHidden(true)
                    Text(String(format: "%d:%02d", elapsed / 60, elapsed % 60))
                        .font(.footnote.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(p.textBase)
                }
            }

        case .transcribing:
            if let warmupStart = viewModel.speechModelWarmupStartedAt,
               viewModel.config.transcriptionEngine == .cohereNano {
                TimelineView(.periodic(from: warmupStart, by: 1.0)) { context in
                    let elapsed = context.date.timeIntervalSince(warmupStart)
                    Text(elapsed >= 4.0 ? "Preparing speech…" : "Loading speech model…")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(p.textMuted)
                        .lineLimit(1)
                }
            } else {
                Text("Transcribing…")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(p.textMuted)
                    .lineLimit(1)
            }

        case .cleaningUp:
            if viewModel.isLoadingLocalCleanupModel,
               let warmupStart = viewModel.localCleanupWarmupStartedAt {
                TimelineView(.periodic(from: warmupStart, by: 1.0)) { context in
                    let elapsed = max(0, Int(context.date.timeIntervalSince(warmupStart)))
                    let showOneTime = viewModel.isLocalCleanupLoadingColdCompile || elapsed >= 2
                    Text(showOneTime ? "Setup" : "Cleaning up…")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(p.textMuted)
                        .lineLimit(1)
                }
            } else {
                Text("Cleaning up…")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(p.textMuted)
                    .lineLimit(1)
            }

        case .inserted(let status):
            let statusLabel: String = switch status {
            case .rawFallback: "Transcript Inserted"
            case .onDeviceFallback: "Cleaned on Device"
            case .cleaned: "Inserted"
            }
            HStack(spacing: 5) {
                Image(systemName: "checkmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color(uiColor: .systemGreen))
                    .accessibilityHidden(true)
                Text(statusLabel)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(p.textMuted)
                    .lineLimit(1)
            }

        case .error(let message):
            Text(message)
                .font(.footnote.weight(.medium))
                .foregroundStyle(Color(uiColor: .systemRed))
                .lineLimit(2)
                .minimumScaleFactor(isAccessibilityText ? 0.92 : 0.9)
                .truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var activeStageBadgeText: String {
        let language = viewModel.activeLanguage.displayName
        switch viewModel.effectiveCleanupState {
        case .off:
            return "\(language) · Cleanup Off"
        case .bypassedForLanguage:
            return "\(language) · Speech only"
        case .active:
            return language
        }
    }

    @ViewBuilder
    private func trailingActions(palette p: KeyboardChromePalette) -> some View {
        let showsTopBarUndo = !viewModel.needsInputModeSwitchKey && viewModel.canUndoLastDictation && !isStageActive
        let compactIconOnly = isAccessibilityText && (viewModel.heldDictation != nil || showsTopBarUndo)
        let compactShortOffLabel = viewModel.heldDictation != nil || showsTopBarUndo || isAccessibilityText
        if case .error = viewModel.state {
            HStack(spacing: 4) {
                if viewModel.canRetryLastCapture {
                    Button {
                        viewModel.retryLastDictation()
                    } label: {
                        Text("Retry")
                            .font(.footnote.weight(.medium))
                            .lineLimit(1)
                            .fixedSize()
                            .foregroundStyle(p.textBase)
                            .padding(.horizontal, 11)
                            .frame(height: isAccessibilityText ? 34 : 28)
                            .background(p.chipActiveFill, in: Capsule())
                            .frame(minHeight: topBarHeight)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(KeyboardPillButtonStyle())
                }

                Button {
                    viewModel.dismissError()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(p.textMuted)
                        .frame(width: isAccessibilityText ? 34 : 28, height: isAccessibilityText ? 34 : 28)
                        .background(p.chipIdleFill, in: Circle())
                        .frame(width: isAccessibilityText ? 44 : 36, height: topBarHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(KeyboardPillButtonStyle())
                .accessibilityLabel("Dismiss error")
            }
        } else if isStageActive {
            Text(activeStageBadgeText)
                .font(.footnote)
                .foregroundStyle(p.textMuted)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        } else {
            HStack(spacing: 4) {
                if viewModel.heldDictation != nil && !isStageActive {
                    HStack(spacing: 2) {
                        Button {
                            viewModel.insertHeldDictation()
                        } label: {
                            Text("Paste")
                                .font(.footnote.weight(.medium))
                                .lineLimit(1)
                                .fixedSize()
                                .foregroundStyle(p.textBase)
                                .padding(.horizontal, 11)
                                .frame(height: isAccessibilityText ? 34 : 28)
                                .background(p.chipActiveFill, in: Capsule())
                                .frame(minHeight: topBarHeight)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(KeyboardPillButtonStyle())

                        Button(role: .destructive) {
                            viewModel.dismissHeldDictation()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Color(uiColor: .systemRed))
                                .frame(width: isAccessibilityText ? 32 : 26, height: isAccessibilityText ? 32 : 26)
                                .background(p.chipIdleFill, in: Circle())
                                .frame(width: isAccessibilityText ? 40 : 34, height: topBarHeight)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(KeyboardPillButtonStyle())
                        .accessibilityLabel("Dismiss held dictation")
                    }
                } else if showsTopBarUndo {
                    Button {
                        viewModel.undoLastDictation()
                    } label: {
                        Text("Undo")
                            .font(.footnote.weight(.medium))
                            .lineLimit(1)
                            .fixedSize()
                            .foregroundStyle(p.textMuted)
                            .padding(.horizontal, 10)
                            .frame(height: isAccessibilityText ? 34 : 28)
                            .background(p.chipIdleFill, in: Capsule())
                            .frame(minHeight: topBarHeight)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(KeyboardPillButtonStyle())
                }

                if viewModel.setupIssue == nil {
                    let effectiveState = viewModel.effectiveCleanupState
                    let isEffectivelyActive = effectiveState.isActive
                    let warmupLocked = viewModel.isBlockingForModelWarmup
                    let styleLabelText: String = switch effectiveState {
                    case .active:
                        viewModel.config.style.displayName
                    case .bypassedForLanguage:
                        viewModel.transientStatusNotice ?? "Speech only"
                    case .off:
                        compactShortOffLabel ? "Off" : "Cleanup Off"
                    }
                    let styleA11yValue: String = switch effectiveState {
                    case .active:
                        viewModel.config.style.displayName
                    case .bypassedForLanguage:
                        "Speech only. Clear Cleanup cleans up English only."
                    case .off:
                        "Cleanup off, speech only"
                    }
                    let styleA11yHint: String = switch effectiveState {
                    case .active:
                        "Opens writing styles and cleanup off"
                    case .bypassedForLanguage:
                        "Opens options to switch to English or turn cleanup off"
                    case .off:
                        viewModel.config.displayActiveProvider(for: viewModel.hardwareProfile).map {
                            "Choose a style to turn on cleanup using \($0.displayName)"
                        } ?? "Choose a cleanup provider in Clear Dictation Settings"
                    }
                    Button {
                        viewModel.cancelPendingAutoStart()
                        viewModel.clearTransientStatusNotice()
                        pendingStyleForEnglishSwitch = nil
                        showStyleTray = true
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: isEffectivelyActive ? "pencil.and.scribble" : "pencil.slash")
                            if !compactIconOnly {
                                Text(styleLabelText)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.75)
                                Image(systemName: "chevron.down")
                                    .font(.caption2.weight(.semibold))
                            }
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(isEffectivelyActive ? p.textBase : p.textMuted)
                        .opacity(warmupLocked ? 0.45 : 1.0)
                        .frame(minWidth: 44, minHeight: topBarHeight)
                        .padding(.horizontal, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(KeyboardPillButtonStyle())
                    .disabled(warmupLocked)
                    .accessibilityLabel("Writing style")
                    .accessibilityValue(styleA11yValue)
                    .accessibilityHint(styleA11yHint)
                }
            }
        }
    }

    private func languagePillLabel(
        _ language: DictationLanguage,
        active: Bool,
        roomy: Bool,
        palette p: KeyboardChromePalette
    ) -> some View {
        Text(language.shortLabel)
            .font(.caption.weight(.semibold))
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(active ? p.textBase : p.textMuted)
            .padding(.horizontal, isAccessibilityText ? (roomy ? 9 : 6) : (roomy ? 10 : 8))
            .frame(minWidth: isAccessibilityText ? (roomy ? 34 : 28) : (roomy ? 36 : 32))
            .frame(height: isAccessibilityText ? 30 : 24)
            .background(active ? p.chipActiveFill : Color.clear, in: Capsule())
            .frame(minWidth: isAccessibilityText ? (roomy ? 40 : 32) : (roomy ? 40 : 34), minHeight: topBarHeight)
            .contentShape(Rectangle())
    }

    private func languageSegmentedSwitch(
        palette p: KeyboardChromePalette,
        closesStyleTray: Bool
    ) -> some View {
        let languages = viewModel.availableLanguages
        let roomy = languages.count == 2
        return HStack(spacing: 2) {
            ForEach(languages, id: \.self) { language in
                let active = viewModel.activeLanguage == language
                Button {
                    viewModel.selectLanguage(language)
                    if closesStyleTray {
                        pendingStyleForEnglishSwitch = nil
                        showStyleTray = false
                    }
                } label: {
                    languagePillLabel(language, active: active, roomy: roomy, palette: p)
                }
                .buttonStyle(KeyboardPillButtonStyle())
                .accessibilityLabel(language.displayName)
                .accessibilityAddTraits(active ? AccessibilityTraits.isSelected : [])
            }
        }
        .padding(.horizontal, 2)
        .background {
            Capsule()
                .fill(p.chipIdleFill)
                .frame(height: isAccessibilityText ? 34 : 28)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder
    private func styleTrayBar(palette p: KeyboardChromePalette, horizontalInset: CGFloat) -> some View {
        let chipHorizontalPadding: CGFloat = isAccessibilityText ? 10 : 9
        if let pendingStyle = pendingStyleForEnglishSwitch {
            HStack(spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        Text("English only")
                            .font(.footnote)
                            .foregroundStyle(p.textMuted)
                            .lineLimit(1)
                            .fixedSize()
                            .accessibilityLabel("Clear Cleanup cleans up English only")

                        Button {
                            viewModel.switchToEnglishAndSelectStyle(pendingStyle)
                            pendingStyleForEnglishSwitch = nil
                            showStyleTray = false
                        } label: {
                            Text("Use \(pendingStyle.displayName) in English")
                                .font(.footnote.weight(.semibold))
                                .lineLimit(1)
                                .fixedSize()
                                .foregroundStyle(p.textBase)
                                .padding(.horizontal, chipHorizontalPadding)
                                .frame(height: isAccessibilityText ? 34 : 28)
                                .background(p.trayPrimaryPillFill, in: Capsule())
                                .overlay {
                                    Capsule().strokeBorder(p.trayPrimaryPillBorder, lineWidth: 0.5)
                                }
                                .shadow(color: p.trayPrimaryPillShadow, radius: 1, y: 0.5)
                                .frame(minHeight: topBarHeight)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(KeyboardPillButtonStyle())
                        .accessibilityLabel("Use \(pendingStyle.displayName) in English")

                        Button {
                            pendingStyleForEnglishSwitch = nil
                        } label: {
                            Text("Cancel")
                                .font(.footnote.weight(.medium))
                                .lineLimit(1)
                                .fixedSize()
                                .foregroundStyle(p.textMuted)
                                .padding(.horizontal, chipHorizontalPadding)
                                .frame(height: isAccessibilityText ? 34 : 28)
                                .background(p.chipIdleFill, in: Capsule())
                                .frame(minHeight: topBarHeight)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(KeyboardPillButtonStyle())
                    }
                    .padding(.leading, horizontalInset)
                    .padding(.trailing, 2)
                }
                .scrollEdgeEffectHidden(true, for: .all)

                trayCloseButton(palette: p)
                    .padding(.trailing, max(0, horizontalInset - 4))
            }
            .frame(height: topBarHeight)
        } else if viewModel.isCleanupBypassedForLanguage {
            HStack(spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        Text("English only")
                            .font(.footnote)
                            .foregroundStyle(p.textMuted)
                            .lineLimit(1)
                            .fixedSize()
                            .accessibilityLabel("Clear Cleanup cleans up English only")

                        Button {
                            viewModel.switchToEnglishAndResumeCleanup()
                            showStyleTray = false
                        } label: {
                            Text("Switch to English")
                                .font(.footnote.weight(.semibold))
                                .lineLimit(1)
                                .fixedSize()
                                .foregroundStyle(p.textBase)
                                .padding(.horizontal, chipHorizontalPadding)
                                .frame(height: isAccessibilityText ? 34 : 28)
                                .background(p.trayPrimaryPillFill, in: Capsule())
                                .overlay {
                                    Capsule().strokeBorder(p.trayPrimaryPillBorder, lineWidth: 0.5)
                                }
                                .shadow(color: p.trayPrimaryPillShadow, radius: 1, y: 0.5)
                                .frame(minHeight: topBarHeight)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(KeyboardPillButtonStyle())

                        Button {
                            viewModel.setCleanupEnabled(false)
                            showStyleTray = false
                        } label: {
                            Text("Turn Cleanup Off")
                                .font(.footnote.weight(.medium))
                                .lineLimit(1)
                                .fixedSize()
                                .foregroundStyle(p.textMuted)
                                .padding(.horizontal, chipHorizontalPadding)
                                .frame(height: isAccessibilityText ? 34 : 28)
                                .background(p.chipIdleFill, in: Capsule())
                                .frame(minHeight: topBarHeight)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(KeyboardPillButtonStyle())
                        .accessibilityLabel("Turn Cleanup Off")
                    }
                    .padding(.leading, horizontalInset)
                    .padding(.trailing, 2)
                }
                .scrollEdgeEffectHidden(true, for: .all)

                trayCloseButton(palette: p)
                    .padding(.trailing, max(0, horizontalInset - 4))
            }
            .frame(height: topBarHeight)
        } else {
            let isOffActive = !viewModel.isCleanupEnabled
            let styleChipPadding: CGFloat = isAccessibilityText ? 10 : 8
            HStack(spacing: 4) {
                ScrollViewReader { scrollProxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            ForEach(DictationStyle.allCases) { style in
                                let active = viewModel.isEffectiveCleanupActive && viewModel.config.style == style
                                Button {
                                    if viewModel.requiresEnglishSwitchToEnableStyle {
                                        pendingStyleForEnglishSwitch = style
                                    } else {
                                        viewModel.selectStyle(style)
                                        showStyleTray = false
                                    }
                                } label: {
                                    Text(style.displayName)
                                        .font(.footnote.weight(.medium))
                                        .lineLimit(1)
                                        .fixedSize()
                                        .foregroundStyle(active ? p.textBase : p.textMuted)
                                        .padding(.horizontal, styleChipPadding)
                                        .frame(height: isAccessibilityText ? 34 : 28)
                                        .background(active ? p.chipActiveFill : p.chipIdleFill, in: Capsule())
                                        .frame(minHeight: topBarHeight)
                                        .contentShape(Rectangle())
                                }
                                .id(style)
                                .buttonStyle(KeyboardPillButtonStyle())
                                .accessibilityAddTraits(active ? .isSelected : [])
                            }
                        }
                        .padding(.leading, horizontalInset)
                        .padding(.trailing, 1)
                    }
                    .scrollEdgeEffectHidden(true, for: .all)
                    .onAppear {
                        if viewModel.isEffectiveCleanupActive {
                            scrollProxy.scrollTo(viewModel.config.style, anchor: .center)
                        }
                    }
                }

                Rectangle()
                    .fill(p.wellBorder)
                    .frame(width: 1, height: 16)
                    .accessibilityHidden(true)

                HStack(spacing: 0) {
                    Button {
                        viewModel.setCleanupEnabled(false)
                        showStyleTray = false
                    } label: {
                        Text("Off")
                            .font(.footnote.weight(.medium))
                            .lineLimit(1)
                            .fixedSize()
                            .foregroundStyle(isOffActive ? p.textBase : p.textMuted)
                            .padding(.horizontal, styleChipPadding)
                            .frame(height: isAccessibilityText ? 34 : 28)
                            .background(isOffActive ? p.chipActiveFill : p.chipIdleFill, in: Capsule())
                            .frame(minWidth: isAccessibilityText ? 44 : 40, minHeight: topBarHeight)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(KeyboardPillButtonStyle())
                    .accessibilityLabel("Cleanup off")
                    .accessibilityValue(isOffActive ? "Selected" : "")
                    .accessibilityHint("Inserts the transcript without cleanup.")
                    .accessibilityAddTraits(isOffActive ? .isSelected : [])

                    trayCloseButton(palette: p)
                }
                .padding(.trailing, max(0, horizontalInset - 4))
            }
            .frame(height: topBarHeight)
        }
    }

    private func trayCloseButton(palette p: KeyboardChromePalette) -> some View {
        Button {
            pendingStyleForEnglishSwitch = nil
            showStyleTray = false
        } label: {
            Image(systemName: "xmark")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(p.textMuted)
                .frame(width: isAccessibilityText ? 34 : 28, height: isAccessibilityText ? 34 : 28)
                .background(p.chipIdleFill, in: Circle())
                .frame(width: isAccessibilityText ? 44 : 36, height: topBarHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(KeyboardPillButtonStyle())
        .accessibilityLabel("Close writing styles")
    }

    // MARK: - Dictation key

    private var primaryStage: some View {
        let p = palette
        let setup = viewModel.setupIssue != nil
        let optimizing = viewModel.isBlockingForModelWarmup
        let hideIdleStage = isStageActive || optimizing
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        return ZStack {
            shape.fill(p.stageFill)

            // Keep the UIKit touch target mounted at full opacity until the touch ends so
            // Hold-to-Talk starts synchronously on `touchesBegan` (0 ms SwiftUI gesture delay)
            // and never drops the active touch when recording controls appear beneath the finger.
            ZStack {
                HStack(spacing: 14) {
                    VoiceTrace()
                        .frame(height: 30)
                    Label(setup ? "Set Up" : "Dictate", systemImage: setup ? "gearshape" : "mic.fill")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(p.textBase)
                        .fixedSize()
                }
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .opacity(hideIdleStage ? 0 : (viewModel.isTrackpadActive ? 0.14 : 1))
                .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: viewModel.isTrackpadActive)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.28), value: optimizing)

                ImmediateDictateTouchOverlay(
                    isEnabled: (!hideIdleStage || isPressingDictate) && !viewModel.isTrackpadActive,
                    onPress: {
                        isPressingDictate = true
                        if !setup {
                            viewModel.beginHoldToTalk()
                        }
                    },
                    onRelease: { isCancelled in
                        isPressingDictate = false
                        if setup {
                            if !isCancelled { viewModel.openCompanionSettings() }
                        } else {
                            viewModel.endHoldToTalk(isCancelled: isCancelled)
                        }
                    }
                )
            }
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(setup ? "Set up Clear Dictation" : "Dictate")
            .accessibilityAction {
                if setup { viewModel.openCompanionSettings() }
                else { viewModel.toggleHandsFreeLock() }
            }
            .allowsHitTesting(!hideIdleStage || isPressingDictate)
            .accessibilityHidden(hideIdleStage)

            if let warmup = viewModel.activeModelWarmupPresentation {
                ModelWarmupDialsView(
                    presentation: warmup,
                    palette: p,
                    isAccessibilityText: isAccessibilityText
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.opacity)
            }

            if isStageActive {
                HStack(spacing: 4) {
                    Button {
                        viewModel.cancelActiveOperation()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.body.weight(.medium))
                            .foregroundStyle(p.textBase)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Cancel")

                    if viewModel.state == .cleaningUp,
                       viewModel.isLoadingLocalCleanupModel,
                       !viewModel.hasStreamedPartialText,
                       let warmupStart = viewModel.localCleanupWarmupStartedAt {
                        TimelineView(.periodic(from: warmupStart, by: 1.0)) { context in
                            let elapsed = max(0, Int(context.date.timeIntervalSince(warmupStart)))
                            let showOneTime = viewModel.isLocalCleanupLoadingColdCompile || elapsed >= 2
                            if showOneTime {
                                ModelWarmupDialsView(
                                    presentation: KeyboardViewModel.ModelWarmupPresentation(
                                        activeStage: .cleanup,
                                        includesBothStages: false,
                                        speechCompletedInSequence: false,
                                        activeStartedAt: warmupStart
                                    ),
                                    palette: p,
                                    isAccessibilityText: isAccessibilityText,
                                    isCompactInline: true
                                )
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                            } else {
                                LiveTrace(viewModel: viewModel)
                                    .frame(height: 39)
                            }
                        }
                    } else {
                        LiveTrace(viewModel: viewModel)
                            .frame(height: 39)
                    }

                    if viewModel.state.isRecording {
                        Button {
                            viewModel.finishRecording()
                        } label: {
                            Image(systemName: "checkmark")
                                .font(.body.weight(.bold))
                                .foregroundStyle(p.stageFill)
                                .frame(width: 44, height: 36)
                                .background(p.accent, in: RoundedRectangle(cornerRadius: 10))
                                .frame(width: Self.doneWidth, height: Self.stageHeight)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Done")
                    } else if viewModel.isInWarmStartGrace {
                        Color.clear
                            .frame(width: Self.doneWidth, height: Self.stageHeight)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    } else {
                        ProgressView()
                            .controlSize(.small)
                            .tint(nil)
                            .frame(width: 44, height: 44)
                    }
                }
                .buttonStyle(KeyboardPillButtonStyle())
            }
        }
        .frame(height: Self.stageHeight)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.28), value: optimizing)
        .overlay {
            if p.isHighContrast || (isPressingDictate && !optimizing) {
                shape.strokeBorder(p.accent, lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
    }

    // MARK: - Bottom Utility Row (pose-aligned native-style keycaps)

    private func utilityRow(layout: KeyboardUtilityLayout) -> some View {
        let p = palette
        let canUndo = viewModel.canUndoLastDictation && !isStageActive
        let keysLockedForStreaming = viewModel.hasStreamedPartialText
        let trackpadActive = viewModel.isTrackpadActive
        let nonSpaceOpacity: Double = trackpadActive ? 0.18 : 1.0
        return HStack(spacing: layout.keySpacing) {
            if layout.showsBottomUndoAndGlobe {
                Button {
                    viewModel.undoLastDictation()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: max(14, layout.glyphPointSize - 1), weight: .medium))
                        .foregroundStyle(canUndo ? p.textBase : p.textMuted.opacity(0.42))
                        .frame(width: layout.undoWidth, height: layout.keyHeight)
                }
                .buttonStyle(PlainKeycapStyle(palette: p, cornerRadius: layout.cornerRadius, isDimmed: !canUndo))
                .disabled(!canUndo || trackpadActive)
                .opacity(nonSpaceOpacity)
                .allowsHitTesting(!trackpadActive)
                .accessibilityLabel("Undo last dictation")

                InputModeSwitchKey(
                    isDark: p.isDark,
                    glyphPointSize: layout.globePointSize,
                    cornerRadius: layout.cornerRadius,
                    onTouchEvent: { fromView, event in
                        viewModel.handleInputModeList(from: fromView, with: event)
                    },
                    onActivate: {
                        viewModel.advanceToNextInputMode()
                    }
                )
                .frame(width: layout.globeWidth, height: layout.keyHeight)
                .opacity(nonSpaceOpacity)
                .allowsHitTesting(!trackpadActive)
            }

            SpacebarTrackpadKey(
                isDark: p.isDark,
                isHighContrast: p.isHighContrast,
                cornerRadius: layout.cornerRadius,
                isDisabled: keysLockedForStreaming,
                canActivateTrackpad: !keysLockedForStreaming && !isStageActive,
                isTrackpadActive: trackpadActive,
                onPrepareHaptics: {
                    viewModel.prepareTrackpadHaptics()
                },
                onTapSpace: {
                    viewModel.insertSpace()
                },
                onTrackpadBegin: {
                    viewModel.beginTrackpadCursorMode()
                },
                onMoveCursor: { offset in
                    viewModel.moveCursor(byCharacterOffset: offset)
                },
                onTrackpadEnd: {
                    viewModel.endTrackpadCursorMode()
                }
            )
            .frame(maxWidth: .infinity)
            .frame(height: layout.keyHeight)

            Button {
                viewModel.insertReturn()
            } label: {
                Image(systemName: "return")
                    .font(.system(size: max(15, layout.glyphPointSize - 1), weight: .medium))
                    .foregroundStyle(keysLockedForStreaming ? p.textMuted.opacity(0.42) : p.textBase)
                    .frame(width: layout.returnWidth, height: layout.keyHeight)
            }
            .buttonStyle(PlainKeycapStyle(palette: p, cornerRadius: layout.cornerRadius, isDimmed: keysLockedForStreaming))
            .disabled(keysLockedForStreaming || trackpadActive)
            .opacity(nonSpaceOpacity)
            .allowsHitTesting(!trackpadActive)
            .accessibilityLabel("Return")

            RepeatingBackspaceKey(
                palette: p,
                width: layout.backspaceWidth,
                height: layout.keyHeight,
                glyphPointSize: max(15, layout.glyphPointSize - 1),
                cornerRadius: layout.cornerRadius,
                isDisabled: keysLockedForStreaming || trackpadActive
            ) { isRepeat in
                viewModel.deleteBackward(withHaptic: !isRepeat)
            }
            .opacity(nonSpaceOpacity)
            .allowsHitTesting(!trackpadActive)
        }
        .frame(height: layout.keyHeight)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: trackpadActive)
    }
}

// MARK: - System-Adaptive Keyboard Chrome Palette (shared tokens)

private extension Color {
    init(token: ClearDictationPalette.RGBA) {
        self.init(red: token.r, green: token.g, blue: token.b, opacity: token.a)
    }
}

private struct KeyboardPillButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.65 : 1.0)
    }
}

private struct KeyboardChromePalette {
    let isDark: Bool
    let isHighContrast: Bool

    var textBase: Color {
        Color(token: isDark ? ClearDictationPalette.textBaseDark : ClearDictationPalette.textBaseLight)
    }

    var textMuted: Color {
        if isHighContrast {
            return Color(token: isDark
                ? ClearDictationPalette.textMutedDarkHighContrast
                : ClearDictationPalette.textMutedLightHighContrast)
        }
        return Color(token: isDark ? ClearDictationPalette.textMutedDark : ClearDictationPalette.textMutedLight)
    }

    var chipIdleFill: Color {
        if isHighContrast {
            return isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.11)
        }
        return isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.06)
    }

    var chipActiveFill: Color {
        if isHighContrast {
            return isDark ? Color.white.opacity(0.24) : Color.black.opacity(0.18)
        }
        return isDark ? Color.white.opacity(0.16) : Color.black.opacity(0.12)
    }

    var trayPrimaryPillFill: Color {
        if isDark {
            return Color.white.opacity(isHighContrast ? 0.28 : 0.20)
        }
        return Color.white.opacity(isHighContrast ? 1.0 : 0.94)
    }

    var trayPrimaryPillBorder: Color {
        if isDark {
            return Color.white.opacity(isHighContrast ? 0.26 : 0.12)
        }
        return Color.black.opacity(isHighContrast ? 0.24 : 0.12)
    }

    var trayPrimaryPillShadow: Color {
        isDark ? .clear : Color.black.opacity(0.08)
    }

    var stageFill: Color {
        isDark ? Color(token: ClearDictationPalette.bgDeep) : Color.white
    }

    var accent: Color {
        Color(token: isDark ? ClearDictationPalette.accentDark : ClearDictationPalette.accentLight)
    }

    var wellBorder: Color {
        if isHighContrast {
            return isDark ? Color.white.opacity(0.24) : Color.black.opacity(0.22)
        }
        return isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.07)
    }

    var keyFill: Color {
        isDark ? Color.white.opacity(0.105) : Color.white
    }

    var keyPressedFill: Color {
        isDark ? Color.white.opacity(0.19) : Color(white: 0.88)
    }

    var keyShadow: Color {
        Color.black.opacity(isDark ? 0.24 : 0.14)
    }
}

/// Native `UIButton` globe key wired to `UIInputViewController.handleInputModeList(from:with:)`
/// so both tap-to-switch and long-press keyboard picker work natively on iPhone and iPad.
private struct InputModeSwitchKey: UIViewRepresentable {
    let isDark: Bool
    let glyphPointSize: CGFloat
    let cornerRadius: CGFloat
    let onTouchEvent: (UIView, UIEvent) -> Void
    let onActivate: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onTouchEvent: onTouchEvent, onActivate: onActivate)
    }

    func makeUIView(context: Context) -> GlobeKeycapButton {
        let button = GlobeKeycapButton(type: .custom)
        button.accessibilityLabel = "Next keyboard"
        button.onAccessibilityActivate = onActivate
        button.addTarget(
            context.coordinator,
            action: #selector(Coordinator.handleTouch(_:forEvent:)),
            for: .allTouchEvents
        )
        button.applyStyle(isDark: isDark, glyphPointSize: glyphPointSize, cornerRadius: cornerRadius)
        return button
    }

    func updateUIView(_ uiView: GlobeKeycapButton, context: Context) {
        context.coordinator.onTouchEvent = onTouchEvent
        context.coordinator.onActivate = onActivate
        uiView.onAccessibilityActivate = onActivate
        uiView.applyStyle(isDark: isDark, glyphPointSize: glyphPointSize, cornerRadius: cornerRadius)
    }

    @MainActor
    final class Coordinator: NSObject {
        var onTouchEvent: (UIView, UIEvent) -> Void
        var onActivate: () -> Void

        init(
            onTouchEvent: @escaping (UIView, UIEvent) -> Void,
            onActivate: @escaping () -> Void
        ) {
            self.onTouchEvent = onTouchEvent
            self.onActivate = onActivate
        }

        @objc func handleTouch(_ sender: UIButton, forEvent event: UIEvent?) {
            // VoiceOver / Switch Control can fire UIControl actions with `event == nil` or empty touches;
            // advance input mode directly instead of passing nil to `handleInputModeList(from:with:)`.
            if let event, event.allTouches?.isEmpty == false {
                onTouchEvent(sender, event)
            } else {
                onActivate()
            }
        }
    }
}

private final class GlobeKeycapButton: UIButton {
    var onAccessibilityActivate: (() -> Void)?
    private var isDarkAppearance = true
    private var currentGlyphPointSize: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerRadius = 8.5
        layer.cornerCurve = .continuous
        layer.shadowOffset = CGSize(width: 0, height: 1)
        layer.shadowRadius = 0.5
        layer.shadowOpacity = 1
        applyStyle(isDark: true, glyphPointSize: 16, cornerRadius: 8.5)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func accessibilityActivate() -> Bool {
        onAccessibilityActivate?()
        return true
    }

    override var isHighlighted: Bool {
        didSet {
            updateFillColor()
        }
    }

    func applyStyle(isDark: Bool, glyphPointSize: CGFloat, cornerRadius: CGFloat) {
        isDarkAppearance = isDark
        if currentGlyphPointSize != glyphPointSize {
            currentGlyphPointSize = glyphPointSize
            let config = UIImage.SymbolConfiguration(pointSize: glyphPointSize, weight: .regular)
            setImage(UIImage(systemName: "globe", withConfiguration: config), for: .normal)
        }
        layer.cornerRadius = cornerRadius
        let ink = isDark ? ClearDictationPalette.textBaseDark : ClearDictationPalette.textBaseLight
        tintColor = UIColor(red: ink.r, green: ink.g, blue: ink.b, alpha: ink.a)
        layer.shadowColor = UIColor.black.withAlphaComponent(isDark ? 0.24 : 0.14).cgColor
        updateFillColor()
    }

    private func updateFillColor() {
        if isHighlighted {
            backgroundColor = isDarkAppearance
                ? UIColor.white.withAlphaComponent(0.19)
                : UIColor(white: 0.88, alpha: 1.0)
        } else {
            backgroundColor = isDarkAppearance
                ? UIColor.white.withAlphaComponent(0.105)
                : UIColor.white
        }
    }
}

private struct PlainKeycapStyle: ButtonStyle {
    let palette: KeyboardChromePalette
    var cornerRadius: CGFloat = 8.5
    var isDimmed: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        let fill: Color = if configuration.isPressed {
            palette.keyPressedFill
        } else if isDimmed {
            palette.keyFill.opacity(0.65)
        } else {
            palette.keyFill
        }
        return configuration.label
            .background(
                fill,
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            )
            .shadow(color: palette.keyShadow.opacity(isDimmed ? 0.5 : 1), radius: 0.5, x: 0, y: 1)
            .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

private struct RepeatingBackspaceKey: View {
    let palette: KeyboardChromePalette
    let width: CGFloat
    let height: CGFloat
    let glyphPointSize: CGFloat
    let cornerRadius: CGFloat
    var isDisabled: Bool = false
    let onDelete: (_ isRepeat: Bool) -> Void

    @GestureState private var isPressing = false
    @State private var repeatTask: Task<Void, Never>?

    private var hitBounds: CGRect {
        CGRect(x: -16, y: -16, width: width + 32, height: height + 32)
    }

    var body: some View {
        Image(systemName: "delete.left")
            .font(.system(size: glyphPointSize, weight: .medium))
            .foregroundStyle(isDisabled ? palette.textMuted.opacity(0.42) : palette.textBase)
            .frame(width: width, height: height)
            .background(
                (isPressing && !isDisabled) ? palette.keyPressedFill : (isDisabled ? palette.keyFill.opacity(0.65) : palette.keyFill),
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            )
            .shadow(color: palette.keyShadow.opacity(isDisabled ? 0.5 : 1), radius: 0.5, x: 0, y: 1)
            .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .allowsHitTesting(!isDisabled)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($isPressing) { value, pressing, _ in
                        pressing = hitBounds.contains(value.location)
                    }
            )
            .onChange(of: isDisabled) { _, disabled in
                if disabled {
                    repeatTask?.cancel()
                    repeatTask = nil
                }
            }
            .onChange(of: isPressing) { wasPressing, nowPressing in
                if !wasPressing && nowPressing && !isDisabled {
                    onDelete(false)
                    repeatTask?.cancel()
                    repeatTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(360))
                        while !Task.isCancelled {
                            onDelete(true)
                            try? await Task.sleep(for: .milliseconds(75))
                        }
                    }
                } else if wasPressing && !nowPressing {
                    repeatTask?.cancel()
                    repeatTask = nil
                }
            }
            .onDisappear {
                repeatTask?.cancel()
                repeatTask = nil
            }
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("Delete")
            .accessibilityAction {
                if !isDisabled {
                    onDelete(false)
                }
            }
    }
}

/// Native UIKit Spacebar keycap supporting both zero-latency tap-to-insert-space and
/// iOS-style trackpad cursor scrubbing (activated via 280 ms hold or immediate horizontal swipe).
/// Keeping touch tracking inside UIKit ensures continuous cursor movement across the full width
/// of the keyboard even after the finger leaves the Space keycap's bounds.
private struct SpacebarTrackpadKey: UIViewRepresentable {
    let isDark: Bool
    let isHighContrast: Bool
    let cornerRadius: CGFloat
    let isDisabled: Bool
    let canActivateTrackpad: Bool
    let isTrackpadActive: Bool
    let onPrepareHaptics: () -> Void
    let onTapSpace: () -> Void
    let onTrackpadBegin: () -> Bool
    let onMoveCursor: (Int) -> Void
    let onTrackpadEnd: () -> Void

    func makeUIView(context: Context) -> SpacebarTrackpadView {
        let view = SpacebarTrackpadView()
        view.onPrepareHaptics = onPrepareHaptics
        view.onTapSpace = onTapSpace
        view.onTrackpadBegin = onTrackpadBegin
        view.onMoveCursor = onMoveCursor
        view.onTrackpadEnd = onTrackpadEnd
        view.applyStyle(
            isDark: isDark,
            isHighContrast: isHighContrast,
            cornerRadius: cornerRadius,
            isDisabled: isDisabled,
            canActivateTrackpad: canActivateTrackpad,
            isTrackpadActive: isTrackpadActive
        )
        return view
    }

    func updateUIView(_ uiView: SpacebarTrackpadView, context: Context) {
        uiView.onPrepareHaptics = onPrepareHaptics
        uiView.onTapSpace = onTapSpace
        uiView.onTrackpadBegin = onTrackpadBegin
        uiView.onMoveCursor = onMoveCursor
        uiView.onTrackpadEnd = onTrackpadEnd
        uiView.applyStyle(
            isDark: isDark,
            isHighContrast: isHighContrast,
            cornerRadius: cornerRadius,
            isDisabled: isDisabled,
            canActivateTrackpad: canActivateTrackpad,
            isTrackpadActive: isTrackpadActive
        )
    }
}

private final class SpacebarTrackpadView: UIView {
    private static let holdActivationDelay: TimeInterval = 0.28
    private static let holdCancelRadius: CGFloat = 14
    private static let swipeActivateHorizontalDistance: CGFloat = 12
    private static let tapBoundsOutset: CGFloat = 18

    var onPrepareHaptics: (() -> Void)?
    var onTapSpace: (() -> Void)?
    var onTrackpadBegin: (() -> Bool)?
    var onMoveCursor: ((Int) -> Void)?
    var onTrackpadEnd: (() -> Void)?

    private let titleLabel = UILabel()

    private var isDarkAppearance = true
    private var isHighContrastAppearance = false
    private var isKeyDisabled = false
    private var allowsTrackpadActivation = true
    private var isExternalTrackpadActive = false

    private weak var activeTouch: UITouch?
    private var touchStartWindowPoint: CGPoint = .zero
    private var lastWindowPoint: CGPoint = .zero
    private var lastEventTimestamp: TimeInterval = 0
    private var isTouchInsideTapBounds = false
    private var isTrackpadEngaged = false
    private var holdWorkItem: DispatchWorkItem?
    private var stepper = SpacebarTrackpadStepper()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = false
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = "Space"
        accessibilityHint = "Hold and drag to move the cursor"

        layer.cornerRadius = 8.5
        layer.cornerCurve = .continuous
        layer.shadowOffset = CGSize(width: 0, height: 1)
        layer.shadowRadius = 0.5
        layer.shadowOpacity = 1

        titleLabel.text = "space"
        titleLabel.font = .systemFont(ofSize: 15, weight: .regular)
        titleLabel.textAlignment = .center
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.isUserInteractionEnabled = false
        addSubview(titleLabel)

        NSLayoutConstraint.activate([
            titleLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        updateVisualAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            cancelTracking(notifyEnd: true)
        }
    }

    override func accessibilityActivate() -> Bool {
        guard !isKeyDisabled else { return false }
        onTapSpace?()
        return true
    }

    func applyStyle(
        isDark: Bool,
        isHighContrast: Bool,
        cornerRadius: CGFloat,
        isDisabled: Bool,
        canActivateTrackpad: Bool,
        isTrackpadActive: Bool
    ) {
        isDarkAppearance = isDark
        isHighContrastAppearance = isHighContrast
        isKeyDisabled = isDisabled
        allowsTrackpadActivation = canActivateTrackpad
        isExternalTrackpadActive = isTrackpadActive
        layer.cornerRadius = cornerRadius
        isUserInteractionEnabled = !isDisabled
        accessibilityTraits = isDisabled ? [.button, .notEnabled] : .button

        if (isDisabled || !canActivateTrackpad) && activeTouch != nil {
            cancelTracking(notifyEnd: true)
        } else if isTrackpadEngaged && !isTrackpadActive {
            // ViewModel ended trackpad mode externally (e.g. handleDisappear without touchesCancelled).
            cancelTracking(notifyEnd: false)
        } else if !canActivateTrackpad && !isTrackpadEngaged {
            cancelHoldTimer()
        }

        updateVisualAppearance()
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        guard !isKeyDisabled, activeTouch == nil, let touch = touches.first else { return }

        activeTouch = touch
        let windowPoint = touch.location(in: window)
        touchStartWindowPoint = windowPoint
        lastWindowPoint = windowPoint
        lastEventTimestamp = touch.timestamp
        isTouchInsideTapBounds = true
        isTrackpadEngaged = false
        stepper.reset()
        updateVisualAppearance()

        onPrepareHaptics?()

        guard allowsTrackpadActivation else { return }
        scheduleHoldTimer()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesMoved(touches, with: event)
        guard let activeTouch, touches.contains(activeTouch) else { return }

        let windowPoint = activeTouch.location(in: window)
        let timestamp = activeTouch.timestamp

        if !isTrackpadEngaged {
            let totalDX = windowPoint.x - touchStartWindowPoint.x
            let totalDY = windowPoint.y - touchStartWindowPoint.y

            if allowsTrackpadActivation,
               abs(totalDX) >= Self.swipeActivateHorizontalDistance,
               abs(totalDX) >= abs(totalDY) * 1.25 {
                engageTrackpad(at: windowPoint, timestamp: timestamp)
                // Use 1x precision on the initial activation step so swipe-to-scrub starts with a controlled nudge.
                let initialSteps = stepper.consume(deltaX: totalDX, deltaTime: 0.1)
                if initialSteps != 0 {
                    onMoveCursor?(initialSteps)
                }
                return
            }

            if hypot(totalDX, totalDY) > Self.holdCancelRadius {
                cancelHoldTimer()
            }

            lastWindowPoint = windowPoint
            lastEventTimestamp = timestamp
            let localPoint = activeTouch.location(in: self)
            let inside = bounds.insetBy(dx: -Self.tapBoundsOutset, dy: -Self.tapBoundsOutset).contains(localPoint)
            if isTouchInsideTapBounds != inside {
                isTouchInsideTapBounds = inside
                updateVisualAppearance()
            }
            return
        }

        let dx = windowPoint.x - lastWindowPoint.x
        let dt = timestamp - lastEventTimestamp
        lastWindowPoint = windowPoint
        lastEventTimestamp = timestamp

        let steps = stepper.consume(deltaX: dx, deltaTime: dt)
        if steps != 0 {
            onMoveCursor?(steps)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        guard let activeTouch, touches.contains(activeTouch) else { return }

        let wasTrackpad = isTrackpadEngaged
        let localPoint = activeTouch.location(in: self)
        let insideTap = bounds.insetBy(dx: -Self.tapBoundsOutset, dy: -Self.tapBoundsOutset).contains(localPoint)

        resetTouchState()

        if wasTrackpad {
            onTrackpadEnd?()
        } else if insideTap && !isKeyDisabled {
            onTapSpace?()
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        guard let activeTouch, touches.contains(activeTouch) else { return }
        cancelTracking(notifyEnd: true)
    }

    private func scheduleHoldTimer() {
        cancelHoldTimer()
        let item = DispatchWorkItem { [weak self] in
            guard let self,
                  self.activeTouch != nil,
                  !self.isTrackpadEngaged,
                  !self.isKeyDisabled,
                  self.allowsTrackpadActivation else {
                return
            }
            self.engageTrackpad(at: self.lastWindowPoint, timestamp: self.lastEventTimestamp)
        }
        holdWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.holdActivationDelay, execute: item)
    }

    private func cancelHoldTimer() {
        holdWorkItem?.cancel()
        holdWorkItem = nil
    }

    private func engageTrackpad(at windowPoint: CGPoint, timestamp: TimeInterval) {
        cancelHoldTimer()
        guard onTrackpadBegin?() ?? false else { return }
        isTrackpadEngaged = true
        lastWindowPoint = windowPoint
        lastEventTimestamp = timestamp
        stepper.reset()
        updateVisualAppearance()
    }

    private func resetTouchState() {
        cancelHoldTimer()
        activeTouch = nil
        isTrackpadEngaged = false
        isTouchInsideTapBounds = false
        stepper.reset()
        updateVisualAppearance()
    }

    private func cancelTracking(notifyEnd: Bool) {
        let wasTrackpad = isTrackpadEngaged
        resetTouchState()
        if notifyEnd && wasTrackpad {
            onTrackpadEnd?()
        }
    }

    private func updateVisualAppearance() {
        let pressed = isTrackpadEngaged || isExternalTrackpadActive || (activeTouch != nil && isTouchInsideTapBounds && !isKeyDisabled)
        if pressed {
            backgroundColor = isDarkAppearance
                ? UIColor.white.withAlphaComponent(0.19)
                : UIColor(white: 0.88, alpha: 1.0)
        } else if isKeyDisabled {
            backgroundColor = isDarkAppearance
                ? UIColor.white.withAlphaComponent(0.105 * 0.65)
                : UIColor.white.withAlphaComponent(0.65)
        } else {
            backgroundColor = isDarkAppearance
                ? UIColor.white.withAlphaComponent(0.105)
                : UIColor.white
        }

        let shadowAlpha: CGFloat = (isDarkAppearance ? 0.24 : 0.14) * (isKeyDisabled ? 0.5 : 1.0)
        layer.shadowColor = UIColor.black.withAlphaComponent(shadowAlpha).cgColor

        let mutedToken: ClearDictationPalette.RGBA
        if isHighContrastAppearance {
            mutedToken = isDarkAppearance
                ? ClearDictationPalette.textMutedDarkHighContrast
                : ClearDictationPalette.textMutedLightHighContrast
        } else {
            mutedToken = isDarkAppearance
                ? ClearDictationPalette.textMutedDark
                : ClearDictationPalette.textMutedLight
        }
        let textAlpha = isKeyDisabled ? mutedToken.a * 0.42 : mutedToken.a
        titleLabel.textColor = UIColor(
            red: mutedToken.r,
            green: mutedToken.g,
            blue: mutedToken.b,
            alpha: textAlpha
        )
        titleLabel.alpha = (isTrackpadEngaged || isExternalTrackpadActive) ? 0 : 1
    }
}

/// Zero-delay UIKit touch overlay for the primary Dictate stage. Fires `onPress` synchronously
/// inside `touchesBegan` (skipping SwiftUI `DragGesture` / `@GestureState` frame latency) while
/// tracking a single active finger through `touchesEnded` / `touchesCancelled`.
private struct ImmediateDictateTouchOverlay: UIViewRepresentable {
    let isEnabled: Bool
    let onPress: () -> Void
    let onRelease: (_ isCancelled: Bool) -> Void

    func makeUIView(context: Context) -> ImmediateDictateTouchView {
        let view = ImmediateDictateTouchView()
        view.backgroundColor = .clear
        view.isOpaque = false
        view.isMultipleTouchEnabled = false
        view.isAccessibilityElement = false
        view.onPress = onPress
        view.onRelease = onRelease
        view.isUserInteractionEnabled = isEnabled
        return view
    }

    func updateUIView(_ uiView: ImmediateDictateTouchView, context: Context) {
        uiView.onPress = onPress
        uiView.onRelease = onRelease
        if uiView.isUserInteractionEnabled != isEnabled {
            uiView.isUserInteractionEnabled = isEnabled
            if !isEnabled {
                uiView.cancelActiveTouchIfNeeded()
            }
        }
    }
}

private final class ImmediateDictateTouchView: UIView {
    var onPress: (() -> Void)?
    var onRelease: ((_ isCancelled: Bool) -> Void)?

    private weak var activeTouch: UITouch?

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            cancelActiveTouchIfNeeded()
        }
    }

    func cancelActiveTouchIfNeeded() {
        guard activeTouch != nil else { return }
        activeTouch = nil
        onRelease?(true)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        guard activeTouch == nil, let touch = touches.first else { return }
        activeTouch = touch
        onPress?()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        guard let activeTouch, touches.contains(activeTouch) else { return }
        self.activeTouch = nil
        onRelease?(false)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        guard let activeTouch, touches.contains(activeTouch) else { return }
        self.activeTouch = nil
        onRelease?(true)
    }
}

/// Only this view observes the incoming 100 ms audio chunks.
private struct LiveTrace: View {
    let viewModel: KeyboardViewModel

    var body: some View {
        VoiceTrace(
            phase: viewModel.showsListeningWaveform ? .listening : .processing,
            levels: viewModel.recentAudioLevels
        )
    }
}

// MARK: - Twin Dials Model Initiation Display

/// Chronograph-inspired model warmup indicator for one-time Neural Engine setup.
/// Displays twin dials (`Cohere Nano` -> `Clear Local`) when both models optimize sequentially
/// (keeping Dial 1 checked off while Dial 2 sweeps, then showing both checked off before revealing
/// Dictate), or a single instrument with a clean digital elapsed readout when only one model warms.
private struct ModelWarmupDialsView: View {
    let presentation: KeyboardViewModel.ModelWarmupPresentation
    let palette: KeyboardChromePalette
    let isAccessibilityText: Bool
    var isCompactInline: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .subheadline) private var scaledPairTitle: CGFloat = 14.5
    @ScaledMetric(relativeTo: .subheadline) private var scaledSingleTitle: CGFloat = 15
    @ScaledMetric(relativeTo: .caption) private var scaledDetail: CGFloat = 12
    @ScaledMetric(relativeTo: .body) private var scaledTimer: CGFloat = 18

    private var pairTitleSize: CGFloat { min(17, max(12.5, scaledPairTitle)) }
    private var singleTitleSize: CGFloat { min(20, max(13, scaledSingleTitle)) }
    private var detailSize: CGFloat { min(14, max(11, scaledDetail)) }
    private var timerSize: CGFloat { min(22, max(14, scaledTimer)) }

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let showPair = presentation.includesBothStages && !isAccessibilityText && !isCompactInline && width >= 292
            let compactPair = width < 332

            Group {
                if showPair {
                    twoStageLayout(compact: compactPair)
                } else {
                    singleStageLayout(compact: isCompactInline || width < 260)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityDescription)
    }

    private var accessibilityDescription: String {
        if presentation.includesBothStages {
            if presentation.isCompleted {
                return "One-time setup complete, Clear Speech and Clear Cleanup ready"
            }
            return presentation.activeStage == .speech
                ? "One-time setup, step 1 of 2, optimizing Clear Speech model"
                : "One-time setup, step 2 of 2, Clear Speech ready, optimizing Clear Cleanup model"
        }
        if presentation.isCompleted {
            return presentation.activeStage == .speech
                ? "One-time setup complete, Clear Speech ready"
                : "One-time setup complete, Clear Cleanup ready"
        }
        return presentation.activeStage == .speech
            ? "One-time setup, optimizing Clear Speech model"
            : "One-time setup, optimizing Clear Cleanup model"
    }

    private func twoStageLayout(compact: Bool) -> some View {
        let speechStatus = Self.dialStatus(for: presentation.speechDialStatus)
        let cleanupStatus = Self.dialStatus(for: presentation.cleanupDialStatus)
        let dialSize: CGFloat = compact ? 28 : 34

        return HStack(spacing: compact ? 7 : 12) {
            instrument(
                title: "Clear Speech",
                status: speechStatus,
                startedAt: presentation.activeStartedAt,
                dialSize: dialSize,
                compact: compact
            )

            // Connector hairline that illuminates left-to-right on speech -> cleanup handoff.
            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(palette.wellBorder)
                    .frame(height: 1)
                Rectangle()
                    .fill(palette.textBase.opacity(0.87))
                    .frame(height: 1)
                    .scaleEffect(
                        x: presentation.connectorFilled ? 1 : 0,
                        y: 1,
                        anchor: .leading
                    )
                    .animation(
                        reduceMotion ? nil : .easeInOut(duration: 0.42),
                        value: presentation.connectorFilled
                    )
            }
            .frame(minWidth: 8, maxWidth: compact ? 24 : 41, maxHeight: 1)
            .accessibilityHidden(true)

            instrument(
                title: "Clear Cleanup",
                status: cleanupStatus,
                startedAt: presentation.activeStartedAt,
                dialSize: dialSize,
                compact: compact
            )
        }
        .padding(.horizontal, compact ? 10 : 16)
        .frame(maxWidth: 420)
    }

    private func singleStageLayout(compact: Bool) -> some View {
        let title = presentation.activeStage == .speech ? "Clear Speech" : "Clear Cleanup"
        let role = presentation.isCompleted
            ? "Ready"
            : (presentation.activeStage == .speech ? "Speech" : "Cleanup")
        let dialSize: CGFloat = (compact || isAccessibilityText) ? 28 : 34
        let dialStatus: ChronoDialView.Status = presentation.isCompleted ? .done : .active

        return HStack(spacing: compact ? 8 : 12) {
            ChronoDialView(
                status: dialStatus,
                startedAt: presentation.activeStartedAt,
                dialSize: dialSize,
                palette: palette
            )

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: compact ? min(15, singleTitleSize - 1.5) : singleTitleSize, weight: .semibold))
                    .foregroundStyle(palette.textBase)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                if !isAccessibilityText {
                    Text(role)
                        .font(.system(size: detailSize, weight: .regular))
                        .foregroundStyle(palette.textMuted)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 6)

            if !presentation.isCompleted {
                TimelineView(.periodic(from: presentation.activeStartedAt, by: 1.0)) { context in
                    let elapsed = max(0, Int(context.date.timeIntervalSince(presentation.activeStartedAt)))
                    Text(Self.formatClock(elapsed))
                        .font(.system(size: compact ? min(16, timerSize - 3) : timerSize, weight: .regular))
                        .tracking(-0.5)
                        .monospacedDigit()
                        .foregroundStyle(palette.textBase)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, compact ? 6 : 16)
    }

    private func instrument(
        title: String,
        status: ChronoDialView.Status,
        startedAt: Date,
        dialSize: CGFloat,
        compact: Bool
    ) -> some View {
        HStack(spacing: compact ? 7 : 10) {
            ChronoDialView(
                status: status,
                startedAt: startedAt,
                dialSize: dialSize,
                palette: palette
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: compact ? min(15, pairTitleSize - 1.5) : pairTitleSize, weight: .semibold))
                    .tracking(-0.25)
                    .foregroundStyle(status == .waiting ? palette.textMuted : palette.textBase)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)

                switch status {
                case .active:
                    if reduceMotion {
                        TimelineView(.periodic(from: startedAt, by: 1.0)) { context in
                            let elapsed = max(0, Int(context.date.timeIntervalSince(startedAt)))
                            Text(Self.formatClock(elapsed))
                                .font(.system(size: detailSize, weight: .regular))
                                .monospacedDigit()
                                .foregroundStyle(palette.textMuted)
                                .lineLimit(1)
                        }
                    } else {
                        Text("Preparing")
                            .font(.system(size: detailSize, weight: .regular))
                            .foregroundStyle(palette.textMuted)
                            .lineLimit(1)
                    }
                case .done:
                    Text("Ready")
                        .font(.system(size: detailSize, weight: .regular))
                        .foregroundStyle(palette.textMuted)
                        .lineLimit(1)
                case .waiting:
                    Text("Up next")
                        .font(.system(size: detailSize, weight: .regular))
                        .foregroundStyle(palette.textMuted.opacity(0.78))
                        .lineLimit(1)
                }
            }
            .frame(minWidth: compact ? 74 : 82, alignment: .leading)
        }
    }

    private static func dialStatus(
        for status: KeyboardViewModel.ModelWarmupPresentation.DialStatus
    ) -> ChronoDialView.Status {
        switch status {
        case .waiting: .waiting
        case .active: .active
        case .done: .done
        }
    }

    private static func formatClock(_ seconds: Int) -> String {
        String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

/// Pure SwiftUI `Path` 40-tick chronograph dial (never uses `Canvas`, which can blank out on
/// iOS keyboard extension resume). Maintains a single persistent view hierarchy across
/// `.waiting -> .active -> .done` so the sweeping hand cross-fades cleanly into the checkmark
/// without identity teardown.
private struct ChronoDialView: View {
    enum Status: Equatable {
        case waiting
        case active
        case done
    }

    private static let tickCount = 40
    private static let trailTickCount = 12
    private static let radiansPerSecond: Double = 1.79
    private static let baseAngleOffset: Double = 0.8

    let status: Status
    let startedAt: Date
    let dialSize: CGFloat
    let palette: KeyboardChromePalette

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .subheadline) private var scaledPairTitle: CGFloat = 14.5
    @ScaledMetric(relativeTo: .subheadline) private var scaledSingleTitle: CGFloat = 15
    @ScaledMetric(relativeTo: .caption) private var scaledDetail: CGFloat = 12
    @ScaledMetric(relativeTo: .body) private var scaledTimer: CGFloat = 18

    private var pairTitleSize: CGFloat { min(17, max(12.5, scaledPairTitle)) }
    private var singleTitleSize: CGFloat { min(20, max(13, scaledSingleTitle)) }
    private var detailSize: CGFloat { min(14, max(11, scaledDetail)) }
    private var timerSize: CGFloat { min(22, max(14, scaledTimer)) }

    var body: some View {
        let scale = dialSize / 36.0
        let center = dialSize / 2.0
        let ink = palette.textBase
        let baseOpacity: Double = switch status {
        case .active: 0.44
        case .done: 0.43
        case .waiting: 0.24
        }

        return ZStack {
            // Persistent base minor ticks (32 radial marks in one Path).
            Self.ticksPath(center: center, scale: scale, majorOnly: false)
                .stroke(ink.opacity(baseOpacity), style: StrokeStyle(lineWidth: 1.0 * scale, lineCap: .round))

            // Persistent base major ticks (8 cardinal/sub-cardinal marks in one Path).
            Self.ticksPath(center: center, scale: scale, majorOnly: true)
                .stroke(ink.opacity(min(1.0, baseOpacity + 0.05)), style: StrokeStyle(lineWidth: 1.55 * scale, lineCap: .round))

            // Waiting center ring (fades smoothly out when active or done).
            Circle()
                .stroke(ink.opacity(0.45), lineWidth: 1.1 * scale)
                .frame(width: 3.3 * scale, height: 3.3 * scale)
                .opacity(status == .waiting ? 1 : 0)

            // Active sweeping hand + luminous trail (fades smoothly out into checkmark on done).
            if status == .active {
                ActiveChronoSweepOverlay(
                    startedAt: startedAt,
                    center: center,
                    scale: scale,
                    ink: ink,
                    hubFill: palette.stageFill,
                    reduceMotion: reduceMotion
                )
                .transition(.opacity)
            }

            // Crisp persistent checkmark (morphs in smoothly on `.done`).
            Path { path in
                path.move(to: CGPoint(x: 11.3 * scale, y: 18.4 * scale))
                path.addLine(to: CGPoint(x: 16.1 * scale, y: 23.1 * scale))
                path.addLine(to: CGPoint(x: 24.8 * scale, y: 13.2 * scale))
            }
            .stroke(ink, style: StrokeStyle(lineWidth: 2.25 * scale, lineCap: .round, lineJoin: .round))
            .opacity(status == .done ? 1 : 0)
            .scaleEffect(status == .done ? 1.0 : 0.78)
        }
        .frame(width: dialSize, height: dialSize)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.32), value: status)
        .accessibilityHidden(true)
    }

    private struct ActiveChronoSweepOverlay: View {
        let startedAt: Date
        let center: CGFloat
        let scale: CGFloat
        let ink: Color
        let hubFill: Color
        let reduceMotion: Bool

        var body: some View {
            if reduceMotion {
                handView(angle: ChronoDialView.baseAngleOffset, showTrail: false)
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
                    let elapsed = max(0, context.date.timeIntervalSince(startedAt))
                    let angle = elapsed * ChronoDialView.radiansPerSecond + ChronoDialView.baseAngleOffset
                    handView(angle: angle, showTrail: true)
                }
            }
        }

        @ViewBuilder
        private func handView(angle: Double, showTrail: Bool) -> some View {
            let normalizedTurn = (angle / (2.0 * .pi)).truncatingRemainder(dividingBy: 1.0)
            let positiveTurn = normalizedTurn < 0 ? normalizedTurn + 1.0 : normalizedTurn
            let leadTickIndex = Int(floor(positiveTurn * Double(ChronoDialView.tickCount))) % ChronoDialView.tickCount

            ZStack {
                if showTrail {
                    ForEach(0..<ChronoDialView.trailTickCount, id: \.self) { step in
                        let idx = (leadTickIndex - step + ChronoDialView.tickCount) % ChronoDialView.tickCount
                        let tickFrac = Double(idx) / Double(ChronoDialView.tickCount)
                        let rawDelta = positiveTurn - tickFrac
                        let delta = rawDelta < 0 ? rawDelta + 1.0 : rawDelta
                        let boost = 0.56 * exp(-delta * 8.0)
                        let isMajor = idx % 5 == 0
                        ChronoDialView.singleTickPath(index: idx, center: center, scale: scale)
                            .stroke(
                                ink.opacity(min(1.0, boost)),
                                style: StrokeStyle(lineWidth: (isMajor ? 1.55 : 1.0) * scale, lineCap: .round)
                            )
                    }
                }

                Path { path in
                    path.move(to: ChronoDialView.polar(angle: angle, radius: -3.1, center: center, scale: scale))
                    path.addLine(to: ChronoDialView.polar(angle: angle, radius: 11.0, center: center, scale: scale))
                }
                .stroke(ink, style: StrokeStyle(lineWidth: 1.6 * scale, lineCap: .round))

                Circle()
                    .fill(ink)
                    .frame(width: 4.4 * scale, height: 4.4 * scale)

                Circle()
                    .fill(hubFill)
                    .frame(width: 1.7 * scale, height: 1.7 * scale)
            }
        }
    }

    fileprivate static func polar(angle: Double, radius: Double, center: CGFloat, scale: CGFloat) -> CGPoint {
        CGPoint(
            x: center + CGFloat(radius * sin(angle)) * scale,
            y: center - CGFloat(radius * cos(angle)) * scale
        )
    }

    fileprivate static func singleTickPath(index: Int, center: CGFloat, scale: CGFloat) -> Path {
        let angle = (2.0 * .pi * Double(index)) / Double(tickCount)
        let inner: Double = (index % 5 == 0) ? 12.6 : 14.4
        var path = Path()
        path.move(to: polar(angle: angle, radius: inner, center: center, scale: scale))
        path.addLine(to: polar(angle: angle, radius: 16.5, center: center, scale: scale))
        return path
    }

    private static func ticksPath(center: CGFloat, scale: CGFloat, majorOnly: Bool) -> Path {
        var path = Path()
        for index in 0..<tickCount {
            let isMajor = (index % 5 == 0)
            guard isMajor == majorOnly else { continue }
            let angle = (2.0 * .pi * Double(index)) / Double(tickCount)
            let inner: Double = isMajor ? 12.6 : 14.4
            path.move(to: polar(angle: angle, radius: inner, center: center, scale: scale))
            path.addLine(to: polar(angle: angle, radius: 16.5, center: center, scale: scale))
        }
        return path
    }
}
