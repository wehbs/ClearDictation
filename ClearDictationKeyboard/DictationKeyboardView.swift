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
    @GestureState private var isPressingDictate = false

    private static let standardTopBarHeight: CGFloat = 40
    private static let accessibilityTopBarHeight: CGFloat = 56
    private static let wellHeight: CGFloat = 44
    private static let controlHeight: CGFloat = 34
    private static let dictateHeight: CGFloat = 36
    private static let wellInset: CGFloat = 5
    private static let cancelWidth: CGFloat = 34
    private static let doneWidth: CGFloat = 66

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
        }
    }

    private func isErrorState(_ state: KeyboardViewModel.DictationState) -> Bool {
        if case .error = state { return true }
        return false
    }

    // MARK: - Top Bar (40 pt status + inline Style chip tray)

    private func topBar(horizontalInset: CGFloat) -> some View {
        let p = palette
        let trayVisible = showStyleTray && viewModel.config.provider != .off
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
            if !isErrorState(viewModel.state) {
                Button {
                    if viewModel.setupIssue != nil {
                        viewModel.openCompanionSettings()
                    } else if !isStageActive {
                        viewModel.toggleHandsFreeLock()
                    }
                } label: {
                    Image(systemName: "waveform")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(p.textBase)
                        .frame(width: 34, height: topBarHeight, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(KeyboardPillButtonStyle())
                .disabled(isStageActive && viewModel.setupIssue == nil)
                .accessibilityLabel(viewModel.setupIssue != nil ? "Set up Clear Dictation" : "Dictate")
            }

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
                        Circle()
                            .fill(p.warning)
                            .frame(width: 6, height: 6)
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
            } else {
                Text("Ready")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(p.textMuted)
                    .lineLimit(1)
            }

        case .connecting:
            Text("Starting…")
                .font(.footnote.weight(.medium))
                .foregroundStyle(p.textMuted)
                .lineLimit(1)

        case .recording(let startedAt, _):
            TimelineView(.periodic(from: startedAt, by: 1.0)) { context in
                let elapsed = max(0, Int(context.date.timeIntervalSince(startedAt)))
                HStack(spacing: 6) {
                    Circle()
                        .fill(p.danger)
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                    Text(String(format: "%d:%02d", elapsed / 60, elapsed % 60))
                        .font(.footnote.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(p.textBase)
                }
            }

        case .transcribing:
            Text("Transcribing…")
                .font(.footnote.weight(.medium))
                .foregroundStyle(p.textMuted)
                .lineLimit(1)

        case .cleaningUp:
            Text("Cleaning up…")
                .font(.footnote.weight(.medium))
                .foregroundStyle(p.textMuted)
                .lineLimit(1)

        case .inserted(let status):
            let statusLabel: String = switch status {
            case .rawFallback: "Inserted Raw"
            case .onDeviceFallback: "Inserted On-Device"
            case .cleaned: "Inserted"
            }
            HStack(spacing: 5) {
                Circle()
                    .fill(p.success)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text(statusLabel)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(p.textMuted)
                    .lineLimit(1)
            }

        case .error(let message):
            Text(message)
                .font(.footnote.weight(.medium))
                .foregroundStyle(p.danger)
                .lineLimit(2)
                .minimumScaleFactor(isAccessibilityText ? 0.92 : 0.9)
                .truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func trailingActions(palette p: KeyboardChromePalette) -> some View {
        let canAdjustStyleOrLanguage = !isStageActive && viewModel.setupIssue == nil
        let compactStyleControl = isAccessibilityText
            && (viewModel.heldDictation != nil || viewModel.canUndoLastDictation || isStageActive)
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

                        Button {
                            viewModel.dismissHeldDictation()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(p.textMuted)
                                .frame(width: isAccessibilityText ? 32 : 26, height: isAccessibilityText ? 32 : 26)
                                .background(p.chipIdleFill, in: Circle())
                                .frame(width: isAccessibilityText ? 40 : 34, height: topBarHeight)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(KeyboardPillButtonStyle())
                        .accessibilityLabel("Dismiss held dictation")
                    }
                } else if !viewModel.needsInputModeSwitchKey && viewModel.canUndoLastDictation && !isStageActive {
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

                if viewModel.config.provider == .off {
                    languageSegmentedSwitch(palette: p, closesStyleTray: false)
                        .disabled(!canAdjustStyleOrLanguage)
                        .opacity(canAdjustStyleOrLanguage ? 1 : 0.45)
                } else if compactStyleControl {
                    Button {
                        showStyleTray = true
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(p.textMuted)
                            .frame(width: 34, height: 34)
                            .background(p.chipIdleFill, in: Circle())
                            .frame(width: 44, height: topBarHeight)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(KeyboardPillButtonStyle())
                    .disabled(!canAdjustStyleOrLanguage)
                    .opacity(canAdjustStyleOrLanguage ? 1 : 0.45)
                    .accessibilityLabel("Style: \(viewModel.config.style.displayName), Language: \(viewModel.activeLanguage.displayName)")
                } else {
                    Button {
                        showStyleTray = true
                    } label: {
                        HStack(spacing: 4) {
                            if viewModel.activeLanguage != .english {
                                Text(viewModel.activeLanguage.rawValue.uppercased())
                                    .font(.caption2.weight(.semibold))
                                    .lineLimit(1)
                                    .fixedSize()
                                    .foregroundStyle(p.textBase)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(p.chipActiveFill, in: Capsule())
                            }
                            Text(viewModel.config.style.displayName)
                                .font(.footnote.weight(.medium))
                                .lineLimit(1)
                                .fixedSize(horizontal: !isAccessibilityText, vertical: false)
                            Image(systemName: "chevron.down")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(p.textMuted)
                                .accessibilityHidden(true)
                        }
                        .foregroundStyle(p.textMuted)
                        .padding(.horizontal, 8)
                        .frame(minHeight: topBarHeight)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(KeyboardPillButtonStyle())
                    .disabled(!canAdjustStyleOrLanguage)
                    .opacity(canAdjustStyleOrLanguage ? 1 : 0.45)
                    .accessibilityLabel("Style: \(viewModel.config.style.displayName), Language: \(viewModel.activeLanguage.displayName)")
                }
            }
        }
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
                    Text(language.rawValue.uppercased())
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(active ? p.textBase : p.textMuted)
                        .frame(width: 32, height: 24)
                        .background(active ? p.chipActiveFill : Color.clear, in: Capsule())
                        .frame(minWidth: 34, minHeight: topBarHeight)
                        .contentShape(Rectangle())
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
                .frame(height: 28)
        }
    }

    private func styleTrayBar(palette p: KeyboardChromePalette, horizontalInset: CGFloat) -> some View {
        HStack(spacing: 6) {
            // Compact pinned EN / ES segmented switch so bilingual users can flip language in one tap
            // without scrolling past style presets or leaving the host app.
            languageSegmentedSwitch(palette: p, closesStyleTray: true)
                .padding(.leading, horizontalInset)

            Rectangle()
                .fill(p.wellBorder)
                .frame(width: 1, height: 16)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(DictationStyle.allCases) { style in
                        let active = viewModel.config.style == style
                        Button {
                            viewModel.selectStyle(style)
                            showStyleTray = false
                        } label: {
                            Text(style.displayName)
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(active ? p.textBase : p.textMuted)
                                .padding(.horizontal, 11)
                                .frame(height: isAccessibilityText ? 34 : 28)
                                .background(active ? p.chipActiveFill : p.chipIdleFill, in: Capsule())
                                .frame(minHeight: topBarHeight)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(KeyboardPillButtonStyle())
                        .accessibilityAddTraits(active ? .isSelected : [])
                    }
                }
                .padding(.leading, 2)
                .padding(.trailing, 4)
            }
            .scrollEdgeEffectHidden(true, for: .all)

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
            .padding(.trailing, max(0, horizontalInset - 4))
            .accessibilityLabel("Close styles and language")
        }
        .frame(height: topBarHeight)
    }

    // MARK: - Primary 44 pt Recessed Stage Well

    private var primaryStage: some View {
        let p = palette
        let showConnecting = viewModel.state.isConnecting
        let showRecording = viewModel.state.isRecording
        let showProcessing = viewModel.state.isProcessing
        let showCancel = showConnecting || showRecording || showProcessing
        let showIdle = !showCancel
        let hasSetupIssue = viewModel.setupIssue != nil

        let triggerTitle = hasSetupIssue ? "Set Up" : "Dictate"
        let triggerWidth: CGFloat = hasSetupIssue ? 88 : 104
        let leadInset: CGFloat = showCancel ? (Self.wellInset + Self.cancelWidth + 6) : 0
        let trailInset: CGFloat = {
            if showConnecting || showRecording { return Self.wellInset + Self.doneWidth + 6 }
            if showIdle { return Self.wellInset + triggerWidth + 6 }
            return 0
        }()

        return ZStack {
            // Soft recessed capsule well
            Capsule()
                .fill(p.wellFill)
                .overlay(
                    Capsule()
                        .strokeBorder(p.wellBorder, lineWidth: p.isHighContrast ? 1.5 : 1)
                )

            // Calm dot-matrix waveform (isolated leaf view so 10Hz audio updates don't re-render primaryStage)
            WaveformStageView(
                viewModel: viewModel,
                isDark: p.isDark,
                reduceMotion: reduceMotion,
                isRecording: showRecording,
                isProcessing: showProcessing || showConnecting,
                leadingInset: leadInset,
                trailingInset: trailInset
            )
            .clipShape(Capsule())
            .allowsHitTesting(false)

            // Idle trigger: kept mounted while hidden so an in-flight Hold-to-Talk DragGesture
            // still receives `.onEnded` cleanly when state transitions to `.connecting`/`.recording`.
            Group {
                if hasSetupIssue {
                    HStack(spacing: 0) {
                        Spacer(minLength: 0)
                        Button {
                            viewModel.openCompanionSettings()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.up.forward.app.fill")
                                    .font(.footnote.weight(.medium))
                                    .foregroundStyle(p.textMuted)
                                Text(triggerTitle)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(p.textBase)
                            }
                            .frame(width: triggerWidth, height: Self.dictateHeight)
                            .background(p.idleTriggerFill, in: Capsule())
                            .frame(minHeight: Self.wellHeight)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(KeyboardPillButtonStyle())
                        .accessibilityLabel(triggerTitle)
                    }
                    .padding(.horizontal, Self.wellInset)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    HStack(spacing: 0) {
                        Spacer(minLength: 0)
                        HStack(spacing: 6) {
                            Image(systemName: "mic.fill")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(p.textMuted)
                            Text(triggerTitle)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(p.textBase)
                        }
                        .frame(width: triggerWidth, height: Self.dictateHeight)
                        .background(isPressingDictate ? p.controlProminentFill : p.idleTriggerFill, in: Capsule())
                    }
                    .padding(.horizontal, Self.wellInset)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Capsule())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .updating($isPressingDictate) { _, pressing, _ in
                                if !pressing {
                                    pressing = true
                                }
                            }
                    )
                    .onChange(of: isPressingDictate) { wasPressing, nowPressing in
                        if !wasPressing && nowPressing {
                            viewModel.beginHoldToTalk()
                        } else if wasPressing && !nowPressing {
                            viewModel.endHoldToTalk()
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityLabel(triggerTitle)
                    .accessibilityAction {
                        viewModel.toggleHandsFreeLock()
                    }
                }
            }
            .opacity(showIdle ? 1 : 0)
            // Keep hit testing active while a Hold-to-Talk finger is still down so SwiftUI
            // does not cancel the DragGesture the moment `state` enters `.connecting`.
            .allowsHitTesting(showIdle || isPressingDictate)
            .accessibilityHidden(!showIdle)

            // Active controls: Cancel (left) and Spinner / Done (right)
            if showCancel {
                HStack(spacing: 0) {
                    Button {
                        viewModel.cancelActiveOperation()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(p.textMuted)
                            .frame(width: Self.cancelWidth, height: Self.controlHeight)
                            .background(p.controlSubtleFill, in: Circle())
                            .frame(width: 44, height: Self.wellHeight)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(KeyboardPillButtonStyle())
                    .padding(.leading, -5)
                    .accessibilityLabel("Cancel")

                    Spacer(minLength: 0)

                    if showConnecting {
                        ProgressView()
                            .controlSize(.small)
                            .tint(p.textBase)
                            .frame(width: Self.doneWidth, height: Self.controlHeight)
                    } else if showRecording {
                        Button {
                            viewModel.finishRecording()
                        } label: {
                            Text("Done")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(p.textBase)
                                .frame(width: Self.doneWidth, height: Self.controlHeight)
                                .background(p.controlProminentFill, in: Capsule())
                                .frame(minWidth: Self.doneWidth, minHeight: Self.wellHeight)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(KeyboardPillButtonStyle())
                        .accessibilityLabel("Done")
                    }
                }
                .padding(.horizontal, Self.wellInset)
            }
        }
        .frame(height: Self.wellHeight)
        .clipShape(Capsule())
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
                    glyphPointSize: layout.glyphPointSize,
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

    var danger: Color {
        Color(token: isDark ? ClearDictationPalette.danger : ClearDictationPalette.dangerLight)
    }

    var warning: Color {
        Color(token: isDark ? ClearDictationPalette.warning : ClearDictationPalette.warningLight)
    }

    var success: Color {
        Color(token: isDark ? ClearDictationPalette.success : ClearDictationPalette.successLight)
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

    var wellFill: Color {
        isDark ? Color.black.opacity(0.24) : Color.black.opacity(0.05)
    }

    var wellBorder: Color {
        if isHighContrast {
            return isDark ? Color.white.opacity(0.24) : Color.black.opacity(0.22)
        }
        return isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.07)
    }

    var controlSubtleFill: Color {
        isDark ? Color.white.opacity(0.09) : Color.black.opacity(0.07)
    }

    var controlProminentFill: Color {
        isDark ? Color.white.opacity(0.16) : Color.black.opacity(0.12)
    }

    var idleTriggerFill: Color {
        isDark ? Color.white.opacity(0.095) : Color.black.opacity(0.075)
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
            let config = UIImage.SymbolConfiguration(pointSize: glyphPointSize, weight: .medium)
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

private struct WaveformStageView: View {
    let viewModel: KeyboardViewModel
    let isDark: Bool
    let reduceMotion: Bool
    let isRecording: Bool
    let isProcessing: Bool
    let leadingInset: CGFloat
    let trailingInset: CGFloat

    var body: some View {
        DotMatrixBarCanvas(
            levels: viewModel.recentAudioLevels,
            isDark: isDark,
            reduceMotion: reduceMotion,
            isRecording: isRecording,
            isProcessing: isProcessing,
            leadingInset: leadingInset,
            trailingInset: trailingInset
        )
    }
}

/// Subtle braided dot-matrix bar for resting & reactive audio levels
/// using pure SwiftUI Canvas (zero Metal / GPU overhead inside the keyboard extension).
private struct DotMatrixBarCanvas: View {
    let levels: [Float]
    let isDark: Bool
    let reduceMotion: Bool
    let isRecording: Bool
    let isProcessing: Bool
    let leadingInset: CGFloat
    let trailingInset: CGFloat

    private static let pitch: Double = 3.8
    private static let rows = 9
    private static let alphaBuckets = 6

    var body: some View {
        if (isRecording || isProcessing) && !reduceMotion {
            TimelineView(.animation(minimumInterval: 1.0 / 24.0)) { context in
                drawCanvas(phase: context.date.timeIntervalSinceReferenceDate)
            }
        } else {
            drawCanvas(phase: 0)
        }
    }

    private func drawCanvas(phase: Double) -> some View {
        let lead = Double(max(0, leadingInset))
        let trail = Double(max(0, trailingInset))
        let token = isDark ? ClearDictationPalette.waveformDotDark : ClearDictationPalette.waveformDotLight
        let tint: (r: Double, g: Double, b: Double) = (token.r, token.g, token.b)

        return Canvas { context, size in
            let firstX = lead + 6
            let lastX = Double(size.width) - trail - 6
            let span = lastX - firstX
            guard span > Self.pitch * 3, size.height > 8 else { return }

            let columns = max(4, Int((span / Self.pitch).rounded(.down)) + 1)
            let midY = Double(size.height) * 0.5
            let halfRows = Double(Self.rows - 1) * 0.5
            let levelAvg = Double(levels.suffix(6).reduce(0, +)) / Double(max(1, min(6, levels.count)))
            let baseAlpha = isRecording ? 0.86 : (isProcessing ? 0.62 : 0.34)
            let maxAlpha = 0.04 + baseAlpha

            // Batch ~500+ dot ellipses into 6 quantized opacity Paths to slash per-frame CG fill calls.
            var buckets = Array(repeating: Path(), count: Self.alphaBuckets)

            for col in 0..<columns {
                let x = firstX + Double(col) * Self.pitch
                let u = Double(col) / Double(max(1, columns - 1))
                let edgeFade = min(1.0, min((x - firstX) / 22.0, (lastX - x) / 22.0))
                let envelope = sin(.pi * u)

                let amp: Double
                let speed: Double
                if isRecording {
                    let levelIdx = min(levels.count - 1, Int(u * Double(max(1, levels.count - 1))))
                    let localLvl = levels.isEmpty ? 0.15 : Double(levels[levelIdx])
                    amp = (0.28 + 0.72 * min(1.0, max(localLvl, levelAvg) * 2.2)) * halfRows * 0.88 * envelope
                    speed = 3.6
                } else if isProcessing {
                    amp = (0.35 + 0.25 * sin(phase * 2.4 + u * 5.0)) * halfRows * 0.65 * envelope
                    speed = 2.6
                } else {
                    amp = 0.26 * halfRows * envelope
                    speed = 0
                }

                let yA = halfRows + amp * sin(2.0 * .pi * 1.9 * u - phase * speed)
                let yB = halfRows - amp * sin(2.0 * .pi * 1.9 * u - phase * speed + 0.7)

                for row in 0..<Self.rows {
                    let dA = abs(Double(row) - yA)
                    let dB = abs(Double(row) - yB)
                    let litA = exp(-(dA * dA) / 0.55)
                    let litB = exp(-(dB * dB) / 0.55)
                    let lit = min(1.0, max(litA, litB))
                    let alpha = (0.04 + baseAlpha * lit) * edgeFade
                    guard alpha > 0.025 else { continue }
                    let radius = 0.75 + 0.55 * lit
                    let cy = midY + (Double(row) - halfRows) * Self.pitch
                    let rect = CGRect(x: x - radius, y: cy - radius, width: radius * 2, height: radius * 2)
                    let normalized = min(1.0, max(0.0, alpha / maxAlpha))
                    let bucketIdx = min(Self.alphaBuckets - 1, Int(normalized * Double(Self.alphaBuckets)))
                    buckets[bucketIdx].addEllipse(in: rect)
                }
            }

            for idx in 0..<Self.alphaBuckets {
                guard !buckets[idx].isEmpty else { continue }
                let bucketAlpha = ((Double(idx) + 0.5) / Double(Self.alphaBuckets)) * maxAlpha
                context.fill(
                    buckets[idx],
                    with: .color(Color(red: tint.r, green: tint.g, blue: tint.b, opacity: bucketAlpha))
                )
            }
        }
    }
}
