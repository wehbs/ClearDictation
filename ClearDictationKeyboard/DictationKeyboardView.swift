import ClearDictationKit
import SwiftUI

struct DictationKeyboardView: View {
    let viewModel: KeyboardViewModel

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHoldingHero = false
    @State private var startedPressWhileLocked = false

    private var emeraldAccent: Color {
        colorScheme == .dark
            ? Color(red: 0.24, green: 0.86, blue: 0.62)
            : Color(red: 0.07, green: 0.52, blue: 0.37)
    }

    private var tealAccent: Color {
        colorScheme == .dark
            ? Color(red: 0.16, green: 0.78, blue: 0.84)
            : Color(red: 0.06, green: 0.56, blue: 0.64)
    }

    var body: some View {
        ZStack {
            // Ambient fluid soundwave ribbon behind the center stage
            if viewModel.setupIssue == nil || viewModel.state.isRecording || viewModel.state.isProcessing {
                FluidSoundwaveBackdrop(
                    mode: waveMode,
                    audioLevel: currentAudioLevel,
                    emerald: emeraldAccent,
                    teal: tealAccent,
                    colorScheme: colorScheme
                )
                .allowsHitTesting(false)
            }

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
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.clear)
    }

    private var waveMode: SoundwaveMode {
        switch viewModel.state {
        case .recording:
            return .recording
        case .transcribing, .cleaningUp:
            return .processing
        case .inserted:
            return .inserted
        case .idle, .error:
            return .idle
        }
    }

    private var currentAudioLevel: Double {
        if case .recording(_, _, let level) = viewModel.state {
            return Double(min(max(level, 0), 1))
        }
        return 0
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
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 12)
                        .frame(height: 30)
                        .background(pillBackground, in: Capsule())
                        .overlay(Capsule().strokeBorder(pillBorder, lineWidth: 0.75))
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
                    .background(emeraldAccent, in: Capsule())
                }
                .buttonStyle(.plain)
                .transition(.opacity.combined(with: .scale(scale: 0.94)))
            } else if viewModel.setupIssue == nil, viewModel.heldDictation == nil {
                // Quick 1-tap style switcher pill right inside the keyboard
                Button(action: viewModel.cycleStyle) {
                    HStack(spacing: 5) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(emeraldAccent)
                        Text(viewModel.activeStyleName)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 11)
                    .frame(height: 30)
                    .background(pillBackground, in: Capsule())
                    .overlay(Capsule().strokeBorder(pillBorder, lineWidth: 0.75))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Writing style: \(viewModel.activeStyleName). Tap to switch.")
            }
        }
        .animation(.easeInOut(duration: 0.18), value: viewModel.state)
        .animation(.easeInOut(duration: 0.18), value: viewModel.heldDictation != nil)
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
                .overlay(Capsule().strokeBorder(pillBorder, lineWidth: 0.75))
            } else {
                HStack(spacing: 6) {
                    Circle()
                        .fill(emeraldAccent)
                        .frame(width: 6, height: 6)
                    Text(viewModel.config.model)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, 11)
                .frame(height: 30)
                .background(pillBackground, in: Capsule())
                .overlay(Capsule().strokeBorder(pillBorder, lineWidth: 0.75))
            }

        case .recording(let startedAt, let locked, _):
            HStack(spacing: 7) {
                PulsingRecordDot()
                TimelineView(.periodic(from: startedAt, by: 0.2)) { context in
                    Text(Self.formattedElapsed(since: startedAt, now: context.date))
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.primary)
                        .monospacedDigit()
                }
                Text(locked ? "Hands-Free" : "Listening")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(emeraldAccent)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .frame(height: 30)
            .background(pillBackground, in: Capsule())
            .overlay(Capsule().strokeBorder(emeraldAccent.opacity(0.38), lineWidth: 1))

        case .transcribing:
            processingPill(label: "Transcribing…")

        case .cleaningUp:
            processingPill(label: "Polishing…")

        case .inserted(let preview):
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(emeraldAccent)
                Text(preview)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 11)
            .frame(height: 30)
            .background(pillBackground, in: Capsule())
            .overlay(Capsule().strokeBorder(emeraldAccent.opacity(0.35), lineWidth: 1))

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
                .overlay(Capsule().strokeBorder(Color.red.opacity(0.35), lineWidth: 1))
            }
            .buttonStyle(.plain)
        }
    }

    private func processingPill(label: String) -> some View {
        HStack(spacing: 7) {
            ProgressView()
                .controlSize(.mini)
                .tint(emeraldAccent)
            Text(label)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .frame(height: 30)
        .background(pillBackground, in: Capsule())
        .overlay(Capsule().strokeBorder(tealAccent.opacity(0.4), lineWidth: 1))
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
        .background(emeraldAccent, in: Capsule())
        .accessibilityHint(held.text)
    }

    // MARK: - Center Hero Area

    @ViewBuilder
    private var centerHeroArea: some View {
        if let issue = viewModel.setupIssue, !viewModel.state.isRecording, !viewModel.state.isProcessing {
            setupPromptCard(issue)
        } else {
            HStack(spacing: 0) {
                leftSideStage
                    .frame(maxWidth: .infinity)

                heroMicOrb

                rightSideStage
                    .frame(maxWidth: .infinity)
            }
        }
    }

    @ViewBuilder
    private var leftSideStage: some View {
        if viewModel.state.isRecording {
            SymmetricEqualizerBars(
                levels: Array(viewModel.recentAudioLevels.prefix(10)),
                accent: emeraldAccent,
                secondary: tealAccent,
                mirrored: true
            )
            .padding(.horizontal, 12)
            .transition(.opacity)
        } else if viewModel.state.isProcessing {
            ProcessingDotWave(accent: emeraldAccent, secondary: tealAccent)
                .transition(.opacity)
        } else {
            VStack(spacing: 2) {
                Text("Tap or hold")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text("to dictate")
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(.tertiary)
            }
            .multilineTextAlignment(.center)
            .allowsHitTesting(false)
            .transition(.opacity)
        }
    }

    @ViewBuilder
    private var rightSideStage: some View {
        if viewModel.state.isRecording && !viewModel.state.isLockedRecording {
            VStack(spacing: 6) {
                SymmetricEqualizerBars(
                    levels: Array(viewModel.recentAudioLevels.suffix(10)),
                    accent: emeraldAccent,
                    secondary: tealAccent,
                    mirrored: false
                )
                handsFreeCompactPill
            }
            .padding(.horizontal, 10)
            .transition(.opacity)
        } else if viewModel.state.isLockedRecording {
            handsFreeButton
                .transition(.opacity)
        } else if viewModel.state.isProcessing {
            ProcessingDotWave(accent: tealAccent, secondary: emeraldAccent)
                .transition(.opacity)
        } else {
            handsFreeButton
                .transition(.opacity)
        }
    }

    private var heroMicOrb: some View {
        let isRecording = viewModel.state.isRecording
        let isLocked = viewModel.state.isLockedRecording
        let isProcessing = viewModel.state.isProcessing
        let audioLevel = CGFloat(currentAudioLevel)
        let orbSize: CGFloat = 88

        return ZStack {
            // Soft outer aura
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            (isRecording ? emeraldAccent : (isProcessing ? tealAccent : emeraldAccent))
                                .opacity(isRecording ? 0.34 : (isProcessing ? 0.22 : 0.12)),
                            .clear
                        ],
                        center: .center,
                        startRadius: orbSize * 0.35,
                        endRadius: orbSize * (isRecording ? (0.85 + audioLevel * 0.45) : 0.72)
                    )
                )
                .frame(width: orbSize * 1.75, height: orbSize * 1.75)
                .animation(.easeOut(duration: 0.12), value: audioLevel)

            // Reactive pulse ring while recording
            if isRecording {
                Circle()
                    .stroke(
                        LinearGradient(
                            colors: [emeraldAccent.opacity(0.75), tealAccent.opacity(0.45)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 2
                    )
                    .frame(width: orbSize, height: orbSize)
                    .scaleEffect(1.06 + audioLevel * 0.28)
                    .animation(.easeOut(duration: 0.1), value: audioLevel)
            }

            // Rotating aurora ring while transcribing / polishing
            if isProcessing {
                RotatingAuroraRing(size: orbSize + 10, emerald: emeraldAccent, teal: tealAccent)
            }

            // Main sculpted orb
            Circle()
                .fill(heroOrbFill(isRecording: isRecording, isProcessing: isProcessing))
                .frame(width: orbSize, height: orbSize)
                .overlay(
                    Circle()
                        .strokeBorder(heroOrbBorder(isRecording: isRecording, isProcessing: isProcessing), lineWidth: 1.2)
                )
                .shadow(
                    color: isRecording
                        ? emeraldAccent.opacity(0.42)
                        : Color.black.opacity(colorScheme == .dark ? 0.45 : 0.16),
                    radius: isRecording ? 16 : 8,
                    y: isRecording ? 5 : 3
                )

            // Center glyph
            Group {
                if isProcessing {
                    Image(systemName: "waveform")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(emeraldAccent)
                        .symbolEffect(.variableColor.iterative, isActive: isProcessing)
                } else if isLocked {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(.white)
                } else {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 32, weight: .semibold))
                        .foregroundStyle(heroIconForeground(isRecording: isRecording))
                }
            }
        }
        .frame(width: orbSize + 24, height: orbSize + 24)
        .scaleEffect(isHoldingHero && !isLocked ? 0.93 : 1.0)
        .animation(.spring(response: 0.22, dampingFraction: 0.7), value: isHoldingHero)
        .animation(.easeInOut(duration: 0.18), value: isRecording)
        .animation(.easeInOut(duration: 0.18), value: isLocked)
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
                              value.translation.width > 56 {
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
        .accessibilityLabel(isLocked ? "Stop recording" : (isRecording ? "Recording" : "Tap or hold to dictate"))
        .accessibilityAddTraits(.isButton)
    }

    private var handsFreeCompactPill: some View {
        Button(action: viewModel.toggleHandsFreeLock) {
            HStack(spacing: 4) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 10, weight: .semibold))
                Text("Lock")
                    .font(.system(size: 11, weight: .semibold))
            }
            .foregroundStyle(emeraldAccent)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(pillBackground, in: Capsule())
            .overlay(Capsule().strokeBorder(emeraldAccent.opacity(0.45), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var handsFreeButton: some View {
        let isLocked = viewModel.state.isLockedRecording
        let isProcessing = viewModel.state.isProcessing

        Button(action: viewModel.toggleHandsFreeLock) {
            VStack(spacing: 4) {
                Image(systemName: isLocked ? "checkmark.circle.fill" : "waveform.circle")
                    .font(.system(size: 17, weight: .semibold))
                Text(isLocked ? "Finish" : "Hands-Free")
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(isLocked ? .white : .primary)
            .frame(width: 86, height: 52)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(isLocked ? emeraldAccent : keycapFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(
                        isLocked ? Color.white.opacity(0.22) : keycapBorder,
                        lineWidth: 1
                    )
            )
            .shadow(color: isLocked ? emeraldAccent.opacity(0.32) : keycapShadow, radius: isLocked ? 8 : 1.5, y: 1.5)
        }
        .buttonStyle(.plain)
        .disabled(isProcessing)
        .opacity(isProcessing ? 0.45 : 1.0)
        .accessibilityLabel(isLocked ? "Finish hands-free dictation" : "Start hands-free dictation")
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
                .foregroundStyle(emeraldAccent)
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 13)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(keycapFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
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
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(secondaryKeycapFill)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(keycapBorder, lineWidth: 0.75)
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
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(keycapFill)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(keycapBorder, lineWidth: 0.75)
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
                border: keycapBorder,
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
            ? Color.white.opacity(0.09)
            : Color.white.opacity(0.82)
    }

    private var pillBorder: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.11)
            : Color.black.opacity(0.06)
    }

    private var keycapFill: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.13)
            : Color.white.opacity(0.92)
    }

    private var secondaryKeycapFill: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.08)
            : Color(red: 0.72, green: 0.74, blue: 0.77).opacity(0.55)
    }

    private var keycapBorder: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.10)
            : Color.black.opacity(0.06)
    }

    private var keycapShadow: Color {
        colorScheme == .dark
            ? Color.black.opacity(0.35)
            : Color.black.opacity(0.14)
    }

    private func heroOrbFill(isRecording: Bool, isProcessing: Bool) -> AnyShapeStyle {
        if isRecording {
            return AnyShapeStyle(
                LinearGradient(
                    colors: [emeraldAccent, tealAccent],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
        }
        if isProcessing {
            return AnyShapeStyle(
                colorScheme == .dark ? Color(white: 0.15) : Color.white
            )
        }
        // Sculpted editorial ink orb in Light Mode, crisp elevated charcoal in Dark Mode
        return AnyShapeStyle(
            LinearGradient(
                colors: colorScheme == .dark
                    ? [Color(red: 0.18, green: 0.20, blue: 0.20), Color(red: 0.11, green: 0.12, blue: 0.13)]
                    : [Color(red: 0.16, green: 0.17, blue: 0.19), Color(red: 0.09, green: 0.10, blue: 0.12)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        )
    }

    private func heroOrbBorder(isRecording: Bool, isProcessing: Bool) -> Color {
        if isRecording {
            return Color.white.opacity(0.32)
        }
        if isProcessing {
            return emeraldAccent.opacity(0.45)
        }
        return colorScheme == .dark
            ? emeraldAccent.opacity(0.38)
            : Color.white.opacity(0.18)
    }

    private func heroIconForeground(isRecording: Bool) -> Color {
        if isRecording {
            return .white
        }
        return colorScheme == .dark ? emeraldAccent : .white
    }

    private static func formattedElapsed(since start: Date, now: Date) -> String {
        let totalSeconds = max(0, Int(now.timeIntervalSince(start)))
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}

// MARK: - Fluid Soundwave Canvas & Visualizers

private enum SoundwaveMode {
    case idle
    case recording
    case processing
    case inserted
}

private struct FluidSoundwaveBackdrop: View {
    let mode: SoundwaveMode
    let audioLevel: Double
    let emerald: Color
    let teal: Color
    let colorScheme: ColorScheme

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            Canvas { context, size in
                let midY = size.height * 0.50
                let width = size.width
                guard width > 0 else { return }

                let baseAmplitude: Double
                let speed: Double
                let opacityScale: Double

                switch mode {
                case .idle:
                    baseAmplitude = 6.5
                    speed = 0.85
                    opacityScale = colorScheme == .dark ? 0.24 : 0.18
                case .recording:
                    baseAmplitude = 10.0 + audioLevel * 34.0
                    speed = 3.2
                    opacityScale = colorScheme == .dark ? 0.55 : 0.42
                case .processing:
                    baseAmplitude = 14.0
                    speed = 2.4
                    opacityScale = colorScheme == .dark ? 0.45 : 0.34
                case .inserted:
                    baseAmplitude = 8.0
                    speed = 1.2
                    opacityScale = colorScheme == .dark ? 0.30 : 0.22
                }

                let layers: [(freq: Double, phase: Double, ampMult: Double, lineWidth: CGFloat, color: Color, alpha: Double)] = [
                    (2.2, 0.0, 1.0, 2.2, emerald, opacityScale),
                    (3.1, 1.9, 0.72, 1.6, teal, opacityScale * 0.8),
                    (1.6, 3.6, 0.48, 1.2, emerald, opacityScale * 0.55),
                ]

                let step: CGFloat = 6
                for layer in layers {
                    var path = Path()
                    var x: CGFloat = 0
                    var isFirst = true
                    while x <= width {
                        let progress = Double(x / width)
                        // Taper smoothly at the left and right keyboard edges
                        let edgeEnvelope = sin(progress * .pi)
                        let envelope = edgeEnvelope * edgeEnvelope
                        let wave = sin(progress * .pi * 2.0 * layer.freq + t * speed + layer.phase)
                        let harmonic = cos(progress * .pi * 3.0 - t * speed * 0.7 + layer.phase) * 0.35
                        let y = midY + CGFloat((wave + harmonic) * baseAmplitude * layer.ampMult * envelope)

                        if isFirst {
                            path.move(to: CGPoint(x: x, y: y))
                            isFirst = false
                        } else {
                            path.addLine(to: CGPoint(x: x, y: y))
                        }
                        x += step
                    }

                    context.stroke(
                        path,
                        with: .linearGradient(
                            Gradient(colors: [
                                layer.color.opacity(0),
                                layer.color.opacity(layer.alpha),
                                teal.opacity(layer.alpha),
                                layer.color.opacity(0),
                            ]),
                            startPoint: CGPoint(x: 0, y: midY),
                            endPoint: CGPoint(x: width, y: midY)
                        ),
                        style: StrokeStyle(lineWidth: layer.lineWidth, lineCap: .round, lineJoin: .round)
                    )
                }
            }
        }
    }
}

private struct SymmetricEqualizerBars: View {
    let levels: [Float]
    let accent: Color
    let secondary: Color
    let mirrored: Bool

    var body: some View {
        let ordered = mirrored ? Array(levels.reversed()) : levels
        HStack(spacing: 3) {
            ForEach(Array(ordered.enumerated()), id: \.offset) { index, level in
                let ratio = Double(index) / Double(max(ordered.count - 1, 1))
                // Taller near the mic orb, tapering smoothly toward the edges
                let taper = mirrored ? (0.45 + ratio * 0.55) : (1.0 - ratio * 0.55)
                let height = 5 + CGFloat(min(max(level, 0.1), 1.0)) * 34 * CGFloat(taper)
                Capsule(style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [accent, secondary],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(width: 3.5, height: height)
            }
        }
        .frame(height: 40)
        .animation(.easeOut(duration: 0.1), value: levels)
    }
}

private struct ProcessingDotWave: View {
    let accent: Color
    let secondary: Color

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24.0)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate * 4.0
            HStack(spacing: 5) {
                ForEach(0..<5, id: \.self) { index in
                    let wave = (sin(t + Double(index) * 0.7) + 1) * 0.5
                    Capsule(style: .continuous)
                        .fill(index.isMultiple(of: 2) ? accent : secondary)
                        .opacity(0.45 + wave * 0.55)
                        .frame(width: 4, height: 8 + CGFloat(wave) * 18)
                }
            }
            .frame(height: 28)
        }
    }
}

private struct RotatingAuroraRing: View {
    let size: CGFloat
    let emerald: Color
    let teal: Color

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
            let angle = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.4) / 1.4 * 360.0
            Circle()
                .stroke(
                    AngularGradient(
                        colors: [emerald, teal, emerald.opacity(0.1), emerald],
                        center: .center
                    ),
                    lineWidth: 2.5
                )
                .frame(width: size, height: size)
                .rotationEffect(.degrees(angle))
        }
    }
}

private struct PulsingRecordDot: View {
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 15.0)) { timeline in
            let pulse = (sin(timeline.date.timeIntervalSinceReferenceDate * 5.0) + 1) * 0.5
            Circle()
                .fill(Color.red)
                .frame(width: 8, height: 8)
                .opacity(0.45 + pulse * 0.55)
        }
    }
}

// MARK: - Utility Key Components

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
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(fillColor)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: 0.75)
                )
                .shadow(color: shadowColor, radius: 0.5, y: 1)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
    }

    private var fillColor: Color {
        if isSecondary {
            return colorScheme == .dark
                ? Color.white.opacity(0.08)
                : Color(red: 0.72, green: 0.74, blue: 0.77).opacity(0.55)
        }
        return colorScheme == .dark ? Color.white.opacity(0.13) : Color.white.opacity(0.92)
    }

    private var borderColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.06)
    }

    private var shadowColor: Color {
        colorScheme == .dark ? Color.black.opacity(0.35) : Color.black.opacity(0.14)
    }
}

private struct RepeatingBackspaceKey: View {
    let fill: Color
    let border: Color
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
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(fill)
                    .opacity(isPressed ? 0.75 : 1.0)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(border, lineWidth: 0.75)
            )
            .shadow(color: shadow, radius: 0.5, y: 1)
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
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
