import ClearDictationKit
import SwiftUI
import UIKit

struct DictationKeyboardView: View {
    let viewModel: KeyboardViewModel

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var showStyleTray = false
    @State private var isPressingDictate = false

    private static let standardTopBarHeight: CGFloat = 40
    private static let accessibilityTopBarHeight: CGFloat = 56
    private static let stageHeight: CGFloat = 44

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
        .onDisappear {
            showStyleTray = false
            isPressingDictate = false
        }
    }

    private func isErrorState(_ state: KeyboardViewModel.DictationState) -> Bool {
        if case .error = state { return true }
        return false
    }

    // MARK: - Top Bar (40 pt status + inline Style chip tray)

    private func topBar(horizontalInset: CGFloat) -> some View {
        let p = palette
        let trayVisible = showStyleTray && viewModel.setupIssue == nil
        return ZStack {
            if trayVisible {
                styleTrayBar(palette: p, horizontalInset: horizontalInset)
                    .transition(.opacity)
            } else {
                defaultTopBar(palette: p, horizontalInset: horizontalInset)
                    .transition(.opacity)
            }
        }
        .frame(height: topBarHeight)
        .animation(reduceMotion ? .easeInOut(duration: 0.16) : .spring(duration: 0.24, bounce: 0), value: trayVisible)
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
                        Image(systemName: "exclamationmark.triangle")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color(uiColor: .systemOrange))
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
            } else if viewModel.isBlockingForModelWarmup {
                Text("One-time setup")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(p.textMuted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            } else {
                languageSegmentedSwitch(palette: p, closesStyleTray: false)
                    .layoutPriority(2)
            }

        case .connecting:
            Text("Starting…")
                .font(.footnote.weight(.medium))
                .foregroundStyle(p.textMuted)
                .lineLimit(1)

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
               viewModel.config.transcriptionEngine == .cohereNano,
               !viewModel.config.provider.usesDirectAudio {
                TimelineView(.periodic(from: warmupStart, by: 1.0)) { context in
                    let elapsed = context.date.timeIntervalSince(warmupStart)
                    Text(elapsed >= 4.0 ? "Optimizing speech model…" : "Loading speech model…")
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
                    Text(showOneTime ? "One-time setup" : "Cleaning up…")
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
            case .rawFallback: "Inserted Raw"
            case .onDeviceFallback: "Inserted On-Device"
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
        if !viewModel.isCleanupEnabled {
            return "\(language) · Cleanup Off"
        }
        if viewModel.config.provider == .openAIAudio {
            return "\(language) · OpenAI Audio"
        }
        return language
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
                    let cleanupOn = viewModel.isCleanupEnabled
                    let styleLabelText = cleanupOn
                        ? viewModel.config.style.displayName
                        : (compactShortOffLabel ? "Off" : "Cleanup Off")
                    Button {
                        viewModel.cancelPendingAutoStart()
                        showStyleTray = true
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: cleanupOn ? "pencil.and.scribble" : "pencil.slash")
                            if !compactIconOnly {
                                Text(styleLabelText)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.75)
                                Image(systemName: "chevron.down")
                                    .font(.caption2.weight(.semibold))
                            }
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(cleanupOn ? p.textBase : p.textMuted)
                        .frame(minWidth: 44, minHeight: topBarHeight)
                        .padding(.horizontal, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(KeyboardPillButtonStyle())
                    .accessibilityLabel("Writing style")
                    .accessibilityValue(
                        cleanupOn
                            ? viewModel.config.style.displayName
                            : "Cleanup off, speech only"
                    )
                    .accessibilityHint(
                        cleanupOn
                            ? "Opens writing styles and cleanup off"
                            : "Choose a style to turn on cleanup using \(viewModel.config.resolvedActiveProvider.displayName)"
                    )
                }
            }
        }
    }

    private func languagePillLabel(
        _ language: DictationLanguage,
        active: Bool,
        palette p: KeyboardChromePalette
    ) -> some View {
        Text(language.shortLabel)
            .font(.caption.weight(.semibold))
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(active ? p.textBase : p.textMuted)
            .padding(.horizontal, isAccessibilityText ? 6 : 8)
            .frame(minWidth: isAccessibilityText ? 28 : 32)
            .frame(height: isAccessibilityText ? 30 : 24)
            .background(active ? p.chipActiveFill : Color.clear, in: Capsule())
            .frame(minWidth: isAccessibilityText ? 32 : 34, minHeight: topBarHeight)
            .contentShape(Rectangle())
    }

    private func languageSegmentedSwitch(
        palette p: KeyboardChromePalette,
        closesStyleTray: Bool
    ) -> some View {
        HStack(spacing: 2) {
            ForEach(DictationLanguage.allCases, id: \.self) { language in
                let active = viewModel.activeLanguage == language
                Button {
                    viewModel.selectLanguage(language)
                    if closesStyleTray {
                        showStyleTray = false
                    }
                } label: {
                    languagePillLabel(language, active: active, palette: p)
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

    private func styleTrayBar(palette p: KeyboardChromePalette, horizontalInset: CGFloat) -> some View {
        let isOffActive = !viewModel.isCleanupEnabled
        let chipHorizontalPadding: CGFloat = isAccessibilityText ? 10 : 8
        return HStack(spacing: 4) {
            ScrollViewReader { scrollProxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(DictationStyle.allCases) { style in
                            let active = viewModel.isCleanupEnabled && viewModel.config.style == style
                            Button {
                                viewModel.selectStyle(style)
                                showStyleTray = false
                            } label: {
                                Text(style.displayName)
                                    .font(.footnote.weight(.medium))
                                    .lineLimit(1)
                                    .fixedSize()
                                    .foregroundStyle(active ? p.textBase : p.textMuted)
                                    .padding(.horizontal, chipHorizontalPadding)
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
                    if viewModel.isCleanupEnabled {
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
                        .padding(.horizontal, chipHorizontalPadding)
                        .frame(height: isAccessibilityText ? 34 : 28)
                        .background(isOffActive ? p.chipActiveFill : p.chipIdleFill, in: Capsule())
                        .frame(minWidth: isAccessibilityText ? 44 : 40, minHeight: topBarHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(KeyboardPillButtonStyle())
                .accessibilityLabel("Cleanup off")
                .accessibilityValue(isOffActive ? "Selected" : "")
                .accessibilityHint("Turns off AI cleanup for faster speech-to-text")
                .accessibilityAddTraits(isOffActive ? .isSelected : [])

                Button {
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
            .padding(.trailing, max(0, horizontalInset - 4))
        }
        .frame(height: topBarHeight)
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
                .opacity(hideIdleStage ? 0 : 1)

                ImmediateDictateTouchOverlay(
                    isEnabled: !hideIdleStage || isPressingDictate,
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
                            viewModel.endHoldToTalk()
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

            if optimizing {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(nil)
                    if viewModel.isBlockingForLocalCleanupWarmup,
                       let start = viewModel.localCleanupWarmupStartedAt {
                        TimelineView(.periodic(from: start, by: 1.0)) { context in
                            let elapsed = max(0, Int(context.date.timeIntervalSince(start)))
                            Text(elapsed >= 2 ? "Optimizing Clear Local (one-time)… \(elapsed)s" : "Optimizing Clear Local (one-time)…")
                                .font(.subheadline.weight(.medium))
                                .monospacedDigit()
                                .foregroundStyle(p.textMuted)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }
                    } else {
                        Text("Optimizing speech model…")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(p.textMuted)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                }
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(
                    viewModel.isBlockingForLocalCleanupWarmup
                        ? "Optimizing Clear Local, one-time setup"
                        : "Optimizing speech model, one-time setup"
                )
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
                                Text(elapsed >= 1 ? "Optimizing Clear Local (one-time)… \(elapsed)s" : "Optimizing Clear Local (one-time)…")
                                    .font(.subheadline.weight(.medium))
                                    .monospacedDigit()
                                    .foregroundStyle(p.textMuted)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.82)
                                    .frame(maxWidth: .infinity)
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
                                .frame(width: 52, height: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Done")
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
                .disabled(!canUndo)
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
            }

            Button {
                viewModel.insertSpace()
            } label: {
                Text("space")
                    .font(.system(size: 15, weight: .regular))
                    .foregroundStyle(keysLockedForStreaming ? p.textMuted.opacity(0.42) : p.textMuted)
                    .frame(maxWidth: .infinity)
                    .frame(height: layout.keyHeight)
            }
            .buttonStyle(PlainKeycapStyle(palette: p, cornerRadius: layout.cornerRadius, isDimmed: keysLockedForStreaming))
            .disabled(keysLockedForStreaming)
            .accessibilityLabel("Space")

            Button {
                viewModel.insertReturn()
            } label: {
                Image(systemName: "return")
                    .font(.system(size: max(15, layout.glyphPointSize - 1), weight: .medium))
                    .foregroundStyle(keysLockedForStreaming ? p.textMuted.opacity(0.42) : p.textBase)
                    .frame(width: layout.returnWidth, height: layout.keyHeight)
            }
            .buttonStyle(PlainKeycapStyle(palette: p, cornerRadius: layout.cornerRadius, isDimmed: keysLockedForStreaming))
            .disabled(keysLockedForStreaming)
            .accessibilityLabel("Return")

            RepeatingBackspaceKey(
                palette: p,
                width: layout.backspaceWidth,
                height: layout.keyHeight,
                glyphPointSize: max(15, layout.glyphPointSize - 1),
                cornerRadius: layout.cornerRadius,
                isDisabled: keysLockedForStreaming
            ) { isRepeat in
                viewModel.deleteBackward(withHaptic: !isRepeat)
            }
        }
        .frame(height: layout.keyHeight)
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
        }
    }
}

private final class ImmediateDictateTouchView: UIView {
    var onPress: (() -> Void)?
    var onRelease: ((_ isCancelled: Bool) -> Void)?

    private weak var activeTouch: UITouch?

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
            phase: viewModel.state.isRecording ? .listening : .processing,
            levels: viewModel.recentAudioLevels
        )
    }
}
