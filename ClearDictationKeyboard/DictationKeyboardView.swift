import ClearDictationKit
import SwiftUI

struct DictationKeyboardView: View {
    let viewModel: KeyboardViewModel

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHoldingHero = false
    @State private var startedPressWhileLocked = false

    var body: some View {
        VStack(spacing: 6) {
            topStatusBar
                .frame(height: 36)

            centerHeroArea
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            bottomUtilityBar
                .frame(height: 44)
        }
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.clear)
    }

    // MARK: - Top Status Bar

    @ViewBuilder
    private var topStatusBar: some View {
        HStack(spacing: 8) {
            statusPill
                .frame(maxWidth: .infinity, alignment: .leading)

            if viewModel.state.isRecording || viewModel.state.isProcessing {
                Button(action: viewModel.cancelActiveOperation) {
                    Text("Cancel")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 12)
                        .frame(height: 30)
                        .background(pillBackground, in: Capsule())
                }
                .buttonStyle(.plain)
                .transition(.opacity.combined(with: .scale(scale: 0.94)))
            } else if case .error = viewModel.state, viewModel.canRetryLastCapture {
                Button(action: viewModel.retryLastDictation) {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11, weight: .bold))
                        Text("Retry")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .background(Color.accentColor, in: Capsule())
                }
                .buttonStyle(.plain)
                .transition(.opacity.combined(with: .scale(scale: 0.94)))
            }
        }
        .animation(.easeInOut(duration: 0.16), value: viewModel.state)
        .animation(.easeInOut(duration: 0.16), value: viewModel.heldDictation != nil)
    }

    @ViewBuilder
    private var statusPill: some View {
        switch viewModel.state {
        case .idle:
            if let held = viewModel.heldDictation {
                heldDictationChip(held)
            } else if let issue = viewModel.setupIssue {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.orange)
                    Text(issue.badgeText)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 11)
                .frame(height: 30)
                .background(pillBackground, in: Capsule())
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "waveform")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(viewModel.providerBadgeText)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, 11)
                .frame(height: 30)
                .background(pillBackground, in: Capsule())
            }

        case .recording(let startedAt, let locked, _):
            HStack(spacing: 8) {
                Circle()
                    .fill(Color.red)
                    .frame(width: 8, height: 8)
                TimelineView(.periodic(from: startedAt, by: 0.2)) { context in
                    Text(Self.formattedElapsed(since: startedAt, now: context.date))
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.primary)
                        .monospacedDigit()
                }
                LiveWaveformStrip(levels: viewModel.recentAudioLevels)
                Text(locked ? "Hands-Free" : "Listening")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 11)
            .frame(height: 30)
            .background(pillBackground, in: Capsule())

        case .transcribing:
            processingPill(label: "Transcribing…")

        case .cleaningUp:
            processingPill(label: "Polishing…")

        case .inserted(let preview):
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.green)
                Text(preview)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 11)
            .frame(height: 30)
            .background(pillBackground, in: Capsule())

        case .error(let message):
            Button(action: viewModel.dismissError) {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.red)
                    Text(message)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, 11)
                .frame(height: 30)
                .background(pillBackground, in: Capsule())
            }
            .buttonStyle(.plain)
        }
    }

    private func processingPill(label: String) -> some View {
        HStack(spacing: 7) {
            ProgressView()
                .controlSize(.mini)
            Text(label)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 11)
        .frame(height: 30)
        .background(pillBackground, in: Capsule())
    }

    private func heldDictationChip(_ held: HeldDictation) -> some View {
        HStack(spacing: 4) {
            Button(action: viewModel.insertHeldDictation) {
                HStack(spacing: 6) {
                    Image(systemName: "text.insert")
                        .font(.system(size: 12, weight: .semibold))
                    Text("Insert last dictation")
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(.white)
                .padding(.leading, 11)
                .padding(.trailing, 6)
                .frame(height: 30)
            }
            .buttonStyle(.plain)

            Button(action: viewModel.dismissHeldDictation) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 24, height: 30)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss held dictation")
        }
        .background(Color.accentColor, in: Capsule())
        .accessibilityHint(held.text)
    }

    // MARK: - Center Hero Area

    @ViewBuilder
    private var centerHeroArea: some View {
        if let issue = viewModel.setupIssue, !viewModel.state.isRecording, !viewModel.state.isProcessing {
            setupPromptCard(issue)
        } else {
            HStack(spacing: 0) {
                // Left column balances the Hands-Free pill so the hero mic stays centered.
                leftHeroHint
                    .frame(maxWidth: .infinity)

                heroMicButton

                handsFreeButton
                    .frame(maxWidth: .infinity)
            }
        }
    }

    @ViewBuilder
    private var leftHeroHint: some View {
        switch viewModel.state {
        case .idle:
            Text("Tap or hold\nto dictate")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .allowsHitTesting(false)
        case .recording(_, let locked, _):
            Text(locked ? "Tap stop\nwhen done" : "Release to send\nor slide →")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .allowsHitTesting(false)
        case .transcribing, .cleaningUp, .inserted, .error:
            Color.clear.frame(height: 1)
        }
    }

    private var heroMicButton: some View {
        let isRecording = viewModel.state.isRecording
        let isLocked = viewModel.state.isLockedRecording
        let isProcessing = viewModel.state.isProcessing
        let audioLevel: CGFloat = {
            if case .recording(_, _, let level) = viewModel.state {
                return CGFloat(min(max(level, 0), 1))
            }
            return 0
        }()

        let buttonSize: CGFloat = 92

        return ZStack {
            // Subtle pulsing audio-level rings while recording.
            if isRecording {
                Circle()
                    .fill(Color.red.opacity(0.14))
                    .frame(width: buttonSize, height: buttonSize)
                    .scaleEffect(1.08 + audioLevel * 0.44)
                    .animation(.easeOut(duration: 0.11), value: audioLevel)

                Circle()
                    .stroke(Color.red.opacity(0.32), lineWidth: 2)
                    .frame(width: buttonSize, height: buttonSize)
                    .scaleEffect(1.04 + audioLevel * 0.26)
                    .animation(.easeOut(duration: 0.09), value: audioLevel)
            }

            Circle()
                .fill(heroButtonFill(isRecording: isRecording, isProcessing: isProcessing))
                .frame(width: buttonSize, height: buttonSize)
                .overlay(
                    Circle()
                        .strokeBorder(heroButtonBorder(isRecording: isRecording), lineWidth: 1)
                )
                .shadow(
                    color: isRecording
                        ? Color.red.opacity(0.35)
                        : Color.black.opacity(colorScheme == .dark ? 0.35 : 0.12),
                    radius: isRecording ? 12 : 6,
                    y: isRecording ? 4 : 2
                )

            Group {
                if isProcessing {
                    ProgressView()
                        .tint(colorScheme == .dark ? .white : .primary)
                        .scaleEffect(1.2)
                } else if isLocked {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(.white)
                } else {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 34, weight: .semibold))
                        .foregroundStyle(isRecording ? .white : .primary)
                }
            }
        }
        .scaleEffect(isHoldingHero && !isLocked ? 0.94 : 1.0)
        .animation(.spring(response: 0.2, dampingFraction: 0.7), value: isHoldingHero)
        .animation(.easeInOut(duration: 0.16), value: isRecording)
        .animation(.easeInOut(duration: 0.16), value: isLocked)
        .contentShape(Circle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if !isHoldingHero {
                        isHoldingHero = true
                        if viewModel.state.isLockedRecording {
                            startedPressWhileLocked = true
                        } else if !viewModel.state.isProcessing {
                            startedPressWhileLocked = false
                            viewModel.beginHoldToTalk()
                        }
                    } else if !startedPressWhileLocked,
                              viewModel.state.isRecording,
                              !viewModel.state.isLockedRecording,
                              value.translation.width > 64 {
                        // Slide right toward Hands-Free pill to lock recording.
                        viewModel.toggleHandsFreeLock()
                    }
                }
                .onEnded { _ in
                    isHoldingHero = false
                    if startedPressWhileLocked {
                        startedPressWhileLocked = false
                        viewModel.toggleHandsFreeLock()
                    } else {
                        viewModel.endHoldToTalk()
                    }
                }
        )
        .allowsHitTesting(!isProcessing)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isLocked ? "Stop recording" : (isRecording ? "Recording" : "Hold to dictate"))
        .accessibilityAddTraits(.isButton)
    }

    @ViewBuilder
    private var handsFreeButton: some View {
        let isRecording = viewModel.state.isRecording
        let isLocked = viewModel.state.isLockedRecording
        let isProcessing = viewModel.state.isProcessing

        Button(action: viewModel.toggleHandsFreeLock) {
            VStack(spacing: 4) {
                Image(systemName: isLocked ? "checkmark.circle.fill" : (isRecording ? "lock.fill" : "lock.open"))
                    .font(.system(size: 16, weight: .semibold))
                Text(isLocked ? "Done" : (isRecording ? "Lock" : "Hands-Free"))
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(isLocked ? .white : (isRecording ? Color.red : .primary))
            .frame(width: 82, height: 52)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(isLocked ? Color.accentColor : keycapFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(
                        isRecording && !isLocked ? Color.red.opacity(0.45) : keycapBorder,
                        lineWidth: 1
                    )
            )
            .shadow(color: keycapShadow, radius: 1, y: 1)
        }
        .buttonStyle(.plain)
        .disabled(isProcessing)
        .opacity(isProcessing ? 0.45 : 1.0)
        .accessibilityLabel(isLocked ? "Finish hands-free dictation" : (isRecording ? "Lock hands-free" : "Start hands-free dictation"))
    }

    private func setupPromptCard(_ issue: KeyboardViewModel.SetupIssue) -> some View {
        let card = VStack(spacing: 7) {
            HStack(spacing: 8) {
                Image(systemName: issue == .fullAccessRequired ? "lock.shield.fill" : "key.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.orange)
                Text(issue.badgeText)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
            }
            Text(issue.guidanceText)
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)

            if case .missingAPIKeys = issue {
                HStack(spacing: 4) {
                    Text("Open Clear Dictation")
                        .font(.system(size: 12, weight: .semibold))
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 10, weight: .bold))
                }
                .foregroundStyle(Color.accentColor)
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 13)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(keycapFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(keycapBorder, lineWidth: 1)
        )
        .padding(.horizontal, 8)

        return Group {
            if case .missingAPIKeys = issue {
                Button(action: viewModel.openCompanionSettings) {
                    card
                }
                .buttonStyle(.plain)
            } else {
                card
            }
        }
    }

    // MARK: - Bottom Utility Bar

    private var bottomUtilityBar: some View {
        HStack(spacing: 6) {
            if viewModel.needsInputModeSwitchKey {
                UtilityKeyButton(
                    systemImage: "globe",
                    accessibilityLabel: "Next keyboard",
                    width: 44,
                    isSecondary: true,
                    action: viewModel.advanceToNextInputMode
                )
            }

            if viewModel.canUndoLastDictation {
                Button(action: viewModel.undoLastDictation) {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.system(size: 13, weight: .semibold))
                        Text("Undo")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 11)
                    .frame(height: 42)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(secondaryKeycapFill)
                    )
                    .shadow(color: keycapShadow, radius: 0.5, y: 1)
                }
                .buttonStyle(.plain)
                .transition(.opacity.combined(with: .scale(scale: 0.92)))
                .accessibilityLabel("Undo last dictation")
            }

            Button(action: viewModel.insertSpace) {
                Text("space")
                    .font(.system(size: 15, weight: .regular))
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 42)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(keycapFill)
                    )
                    .shadow(color: keycapShadow, radius: 0.5, y: 1)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Space")

            UtilityKeyButton(
                systemImage: "return",
                accessibilityLabel: "Return",
                width: 52,
                isSecondary: true,
                action: viewModel.insertReturn
            )

            RepeatingBackspaceKey(
                fill: secondaryKeycapFill,
                shadow: keycapShadow,
                onDelete: { isRepeat in
                    viewModel.deleteBackward(withHaptic: !isRepeat)
                }
            )
            .frame(width: 52, height: 42)
        }
        .animation(.easeInOut(duration: 0.16), value: viewModel.canUndoLastDictation)
    }

    // MARK: - Adaptive Styling Helpers

    private var pillBackground: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.11)
            : Color.black.opacity(0.06)
    }

    private var keycapFill: Color {
        colorScheme == .dark
            ? Color(white: 0.28)
            : Color.white
    }

    private var secondaryKeycapFill: Color {
        colorScheme == .dark
            ? Color(white: 0.21)
            : Color(red: 0.68, green: 0.70, blue: 0.74).opacity(0.65)
    }

    private var keycapBorder: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.10)
            : Color.black.opacity(0.06)
    }

    private var keycapShadow: Color {
        colorScheme == .dark
            ? Color.black.opacity(0.45)
            : Color.black.opacity(0.22)
    }

    private func heroButtonFill(isRecording: Bool, isProcessing: Bool) -> AnyShapeStyle {
        if isRecording {
            return AnyShapeStyle(
                LinearGradient(
                    colors: [Color(red: 0.98, green: 0.26, blue: 0.24), Color(red: 0.85, green: 0.14, blue: 0.18)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        }
        if isProcessing {
            return AnyShapeStyle(
                colorScheme == .dark ? Color(white: 0.24) : Color(white: 0.94)
            )
        }
        return AnyShapeStyle(
            colorScheme == .dark ? Color(white: 0.27) : Color.white
        )
    }

    private func heroButtonBorder(isRecording: Bool) -> Color {
        if isRecording {
            return Color.white.opacity(0.25)
        }
        return colorScheme == .dark
            ? Color.white.opacity(0.14)
            : Color.black.opacity(0.08)
    }

    private static func formattedElapsed(since start: Date, now: Date) -> String {
        let totalSeconds = max(0, Int(now.timeIntervalSince(start)))
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}

// MARK: - Utility Key Components

private struct LiveWaveformStrip: View {
    let levels: [Float]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(levels.enumerated()), id: \.offset) { _, level in
                let normalized = CGFloat(min(max(level, 0.12), 1.0))
                Capsule(style: .continuous)
                    .fill(Color.red.opacity(0.88))
                    .frame(width: 2.5, height: 3 + normalized * 13)
            }
        }
        .frame(height: 16)
        .animation(.easeOut(duration: 0.1), value: levels)
    }
}

private struct UtilityKeyButton: View {
    let systemImage: String
    let accessibilityLabel: String
    let width: CGFloat
    let isSecondary: Bool
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: width, height: 42)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(fillColor)
                )
                .shadow(color: shadowColor, radius: 0.5, y: 1)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
    }

    private var fillColor: Color {
        if isSecondary {
            return colorScheme == .dark
                ? Color(white: 0.21)
                : Color(red: 0.68, green: 0.70, blue: 0.74).opacity(0.65)
        }
        return colorScheme == .dark ? Color(white: 0.28) : Color.white
    }

    private var shadowColor: Color {
        colorScheme == .dark ? Color.black.opacity(0.45) : Color.black.opacity(0.22)
    }
}

private struct RepeatingBackspaceKey: View {
    let fill: Color
    let shadow: Color
    let onDelete: (_ isRepeat: Bool) -> Void

    @State private var isPressed = false
    @State private var repeatTask: Task<Void, Never>?

    var body: some View {
        Image(systemName: isPressed ? "delete.left.fill" : "delete.left")
            .font(.system(size: 17, weight: .medium))
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(fill)
                    .opacity(isPressed ? 0.75 : 1.0)
            )
            .shadow(color: shadow, radius: 0.5, y: 1)
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard !isPressed else { return }
                        isPressed = true
                        onDelete(false)
                        repeatTask?.cancel()
                        repeatTask = Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(380))
                            while !Task.isCancelled {
                                onDelete(true)
                                try? await Task.sleep(for: .milliseconds(85))
                            }
                        }
                    }
                    .onEnded { _ in
                        stopRepeating()
                    }
            )
            .onDisappear {
                stopRepeating()
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Delete")
            .accessibilityAddTraits(.isButton)
    }

    private func stopRepeating() {
        isPressed = false
        repeatTask?.cancel()
        repeatTask = nil
    }
}
