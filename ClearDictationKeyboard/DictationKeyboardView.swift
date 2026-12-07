import ClearDictationKit
import SwiftUI

struct DictationKeyboardView: View {
    let viewModel: KeyboardViewModel

    @Environment(\.colorScheme) private var systemColorScheme
    @State private var isHoldingHero = false
    @State private var startedPressWhileLocked = false

    private var palette: TactilePalette {
        TactilePalette.resolve(viewModel.config.colorway, systemScheme: systemColorScheme)
    }

    private var currentAudioLevel: Double {
        if case .recording(_, _, let level) = viewModel.state {
            return Double(min(max(level, 0), 1))
        }
        return 0
    }

    var body: some View {
        // Nest the hardware faceplate concentrically inside iOS 26's rounded Liquid Glass keyboard container
        // so its corners align cleanly with the system tray and never clip across the bottom Globe/Mic bar.
        let faceplateShape = RoundedRectangle(cornerRadius: 22, style: .continuous)

        VStack(spacing: 7) {
            topOLEDRail
                .frame(height: 34)

            centerHardwareDeck
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            bottomMechanicalRow
                .frame(height: 42)
        }
        .padding(.horizontal, 10)
        .padding(.top, 9)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            faceplateShape
                .fill(palette.chassisGradient)
                .overlay(
                    faceplateShape
                        .strokeBorder(
                            LinearGradient(
                                colors: [
                                    palette.topBevelHighlight,
                                    palette.cardBorder,
                                    Color.black.opacity(palette.isLightChassis ? 0.14 : 0.45),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 1
                        )
                )
        )
        .clipShape(faceplateShape)
        .shadow(
            color: Color.black.opacity(palette.isLightChassis ? 0.12 : 0.34),
            radius: 6,
            y: 2
        )
        .padding(.horizontal, 6)
        .padding(.top, 5)
        .padding(.bottom, 4)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.clear)
    }

    // MARK: - Top Recessed OLED Telemetry Strip

    private var topOLEDRail: some View {
        HStack(spacing: 8) {
            oledStatusContent
                .frame(maxWidth: .infinity, alignment: .leading)

            oledTrailingControl
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(palette.oledBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(palette.oledBorder, lineWidth: 1)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .stroke(Color.black.opacity(0.65), lineWidth: 2)
                        .blur(radius: 2)
                        .offset(y: 1.5)
                        .mask(RoundedRectangle(cornerRadius: 11, style: .continuous))
                )
        )
        .shadow(color: palette.topBevelHighlight.opacity(palette.isLightChassis ? 0.7 : 0.2), radius: 0.5, y: 1)
        .animation(.easeInOut(duration: 0.16), value: viewModel.state)
        .animation(.easeInOut(duration: 0.16), value: viewModel.heldDictation != nil)
    }

    @ViewBuilder
    private var oledStatusContent: some View {
        switch viewModel.state {
        case .idle:
            if let held = viewModel.heldDictation {
                HStack(spacing: 6) {
                    Button(action: viewModel.insertHeldDictation) {
                        HStack(spacing: 6) {
                            KeyboardLED(color: palette.accentHighlight, size: 7)
                            Text("INSERT LAST DICTATION")
                                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(held.text)

                    Spacer(minLength: 4)

                    Button(action: viewModel.dismissHeldDictation) {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(Color.white.opacity(0.6))
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss held dictation")
                }
            } else if let issue = viewModel.setupIssue {
                HStack(spacing: 7) {
                    KeyboardLED(color: palette.ledAmber, size: 7)
                    Text(issue.badgeText.uppercased())
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(palette.ledAmber)
                        .lineLimit(1)
                }
            } else {
                HStack(spacing: 7) {
                    KeyboardLED(color: palette.ledGreen, size: 7)
                    Text("READY · \(viewModel.activeModelDisplay.uppercased())")
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(Color.white.opacity(0.88))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .truncationMode(.tail)
                }
            }

        case .connecting(let locked):
            HStack(spacing: 7) {
                PulsingKeyboardLED(color: palette.ledAmber, size: 7)
                Text(locked ? "STARTING HANDS-FREE…" : "STARTING MIC…")
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(palette.ledAmber)
                    .lineLimit(1)
            }

        case .recording(let startedAt, let locked, _):
            HStack(spacing: 7) {
                PulsingKeyboardLED(color: palette.ledRed, size: 7)
                TimelineView(.periodic(from: startedAt, by: 0.2)) { context in
                    Text("REC \(Self.formattedElapsed(since: startedAt, now: context.date))")
                        .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                        .monospacedDigit()
                }
                Text("· \(locked ? "HANDS-FREE" : "LIVE")")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(palette.accentHighlight)
                    .lineLimit(1)
            }

        case .transcribing:
            HStack(spacing: 7) {
                PulsingKeyboardLED(color: palette.ledAmber, size: 7)
                Text("TRANSCRIBING…")
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }

        case .cleaningUp:
            HStack(spacing: 7) {
                PulsingKeyboardLED(color: palette.accentHighlight, size: 7)
                Text("POLISHING…")
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }

        case .inserted(let preview):
            HStack(spacing: 7) {
                KeyboardLED(color: palette.ledGreen, size: 7)
                Text(preview)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

        case .error(let message):
            Button(action: viewModel.dismissError) {
                HStack(spacing: 7) {
                    KeyboardLED(color: palette.ledRed, size: 7)
                    Text(message)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private var oledTrailingControl: some View {
        if viewModel.state.isActiveCapture || viewModel.state.isProcessing {
            Button(action: viewModel.cancelActiveOperation) {
                Text("CANCEL")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .tracking(0.5)
                    .foregroundStyle(Color.white.opacity(0.86))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.11), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
        } else if case .error = viewModel.state, viewModel.canRetryLastCapture {
            Button(action: viewModel.retryLastDictation) {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 9.5, weight: .bold))
                    Text("RETRY")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                }
                .foregroundStyle(palette.accentForeground)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(palette.accent, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
        } else if viewModel.setupIssue == nil, viewModel.heldDictation == nil {
            if viewModel.config.transcriptionEngine.supportsStylePresets {
                Button(action: viewModel.cycleStyle) {
                    Text(viewModel.activeStyleName.uppercased())
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .tracking(0.4)
                        .foregroundStyle(palette.accentHighlight)
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Writing style: \(viewModel.activeStyleName). Tap to switch.")
            } else {
                Text("SMART 1-HOP")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .tracking(0.4)
                    .foregroundStyle(palette.accentHighlight)
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
        }
    }

    // MARK: - Center Tactile Hardware Deck

    @ViewBuilder
    private var centerHardwareDeck: some View {
        if let issue = viewModel.setupIssue, !viewModel.state.isActiveCapture, !viewModel.state.isProcessing {
            setupPromptCard(issue)
        } else {
            HStack(spacing: 0) {
                leftSideModule
                    .frame(maxWidth: .infinity)

                recessedShutterMic

                rightSideModule
                    .frame(maxWidth: .infinity)
            }
        }
    }

    @ViewBuilder
    private var leftSideModule: some View {
        if viewModel.state.isRecording {
            // Recessed OLED live LED level meter
            TactileLEDMeter(
                levels: Array(viewModel.recentAudioLevels.suffix(9)),
                accent: palette.accent,
                accentHighlight: palette.accentHighlight,
                oledBackground: palette.oledBackground,
                topHighlight: palette.topBevelHighlight,
                isLightChassis: palette.isLightChassis
            )
            .transition(.opacity)
        } else if viewModel.state.isConnecting {
            VStack(spacing: 5) {
                TactileScannerLEDs(
                    accent: palette.ledAmber,
                    oledBackground: palette.oledBackground,
                    topHighlight: palette.topBevelHighlight,
                    isLightChassis: palette.isLightChassis
                )
                Text("WARMING MIC")
                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    .tracking(0.7)
                    .foregroundStyle(palette.inkSecondary)
            }
            .allowsHitTesting(false)
            .transition(.opacity)
        } else if viewModel.state.isProcessing {
            VStack(spacing: 5) {
                TactileScannerLEDs(
                    accent: palette.accent,
                    oledBackground: palette.oledBackground,
                    topHighlight: palette.topBevelHighlight,
                    isLightChassis: palette.isLightChassis
                )
                Text("PROCESSING")
                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    .tracking(0.7)
                    .foregroundStyle(palette.inkSecondary)
            }
            .allowsHitTesting(false)
            .transition(.opacity)
        } else {
            // Iconic Braun / TE perforated dot speaker grille + engraved legend
            VStack(spacing: 6) {
                SpeakerGrilleDots(
                    dotColor: palette.grilleDot,
                    highlightColor: palette.topBevelHighlight
                )
                Text("TAP OR HOLD")
                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    .tracking(0.7)
                    .foregroundStyle(palette.inkSecondary)
            }
            .allowsHitTesting(false)
            .transition(.opacity)
        }
    }

    @ViewBuilder
    private var rightSideModule: some View {
        if viewModel.state.isRecording && !viewModel.state.isLockedRecording {
            VStack(spacing: 6) {
                TactileLEDMeter(
                    levels: Array(viewModel.recentAudioLevels.prefix(9)),
                    accent: palette.accent,
                    accentHighlight: palette.accentHighlight,
                    oledBackground: palette.oledBackground,
                    topHighlight: palette.topBevelHighlight,
                    isLightChassis: palette.isLightChassis
                )
                lockCompactSwitch
            }
            .transition(.opacity)
        } else {
            handsFreeRockerSwitch
                .transition(.opacity)
        }
    }

    // MARK: - Recessed 3D Sculpted Shutter Mic

    private var recessedShutterMic: some View {
        let isConnecting = viewModel.state.isConnecting
        let isRecording = viewModel.state.isRecording
        let isLockedRecording = viewModel.state.isLockedRecording
        let isLockedCapture = viewModel.state.isLockedCapture
        let isProcessing = viewModel.state.isProcessing
        let audioLevel = CGFloat(currentAudioLevel)

        let wellSize: CGFloat = 104
        let domeSize: CGFloat = 82

        return ZStack {
            // Concave recessed chassis well
            Circle()
                .fill(
                    LinearGradient(
                        colors: [palette.wellShadow, palette.wellHighlight],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: wellSize, height: wellSize)
                .overlay(
                    Circle()
                        .stroke(Color.black.opacity(palette.isLightChassis ? 0.16 : 0.45), lineWidth: 3)
                        .blur(radius: 3)
                        .offset(x: 2, y: 2)
                        .mask(Circle())
                )
                .overlay(
                    Circle()
                        .stroke(palette.topBevelHighlight.opacity(palette.isLightChassis ? 0.75 : 0.25), lineWidth: 1)
                )

            // Reactive perimeter ring while recording
            if isRecording {
                Circle()
                    .stroke(palette.accent, lineWidth: 2.2)
                    .frame(width: wellSize - 8, height: wellSize - 8)
                    .scaleEffect(1.0 + audioLevel * 0.09)
                    .shadow(color: palette.accent.opacity(0.65), radius: 8)
                    .animation(.easeOut(duration: 0.09), value: audioLevel)
            }

            // Rotating dashed ring while warming up or processing
            if isConnecting || isProcessing {
                RotatingHardwareRing(
                    size: wellSize - 8,
                    color: isConnecting ? palette.ledAmber : palette.accent
                )
            }

            // Physical 3D Shutter Dome
            ZStack {
                Circle()
                    .fill(isRecording ? palette.accentDeep : palette.darkKeyLip)
                    .frame(width: domeSize, height: domeSize)
                    .offset(y: (isHoldingHero && !isLockedCapture) || isRecording ? 1.5 : 4)

                Circle()
                    .fill(isRecording ? palette.accentGradient : palette.darkKeyGradient)
                    .frame(width: domeSize, height: domeSize)
                    .overlay(
                        Circle()
                            .strokeBorder(
                                LinearGradient(
                                    colors: [
                                        Color.white.opacity(isRecording ? 0.5 : 0.24),
                                        .clear,
                                        Color.black.opacity(0.28),
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                lineWidth: 1.4
                            )
                    )
                    .shadow(
                        color: isRecording
                            ? palette.accent.opacity(0.45)
                            : Color.black.opacity(palette.isLightChassis ? 0.24 : 0.45),
                        radius: isRecording ? 14 : 8,
                        y: isRecording ? 4 : 5
                    )

                // Center tactile glyph
                Group {
                    if isProcessing {
                        Image(systemName: "waveform")
                            .font(.system(size: 28, weight: .bold))
                            .foregroundStyle(palette.accentHighlight)
                            .symbolEffect(.variableColor.iterative, isActive: isProcessing)
                    } else if isLockedRecording {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(palette.accentForeground)
                            .frame(width: 24, height: 24)
                    } else {
                        Image(systemName: "mic.fill")
                            .font(.system(size: 30, weight: .semibold))
                            .foregroundStyle(isRecording ? palette.accentForeground : palette.darkKeyInk)
                            .opacity(isConnecting ? 0.55 : 1.0)
                    }
                }
            }
            .offset(y: (isHoldingHero && !isLockedCapture) ? 2.5 : (isRecording ? 1.0 : 0))
            .scaleEffect((isHoldingHero && !isLockedCapture) ? 0.96 : 1.0)
        }
        .frame(width: wellSize + 6, height: wellSize + 6)
        .animation(.spring(response: 0.18, dampingFraction: 0.72), value: isHoldingHero)
        .animation(.easeInOut(duration: 0.15), value: isConnecting)
        .animation(.easeInOut(duration: 0.15), value: isRecording)
        .animation(.easeInOut(duration: 0.15), value: isLockedCapture)
        .contentShape(Circle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if !isHoldingHero {
                        isHoldingHero = true
                        if viewModel.state.isLockedCapture {
                            startedPressWhileLocked = true
                        } else if !viewModel.state.isProcessing {
                            startedPressWhileLocked = false
                            viewModel.beginHoldToTalk()
                        }
                    } else if !startedPressWhileLocked,
                              viewModel.state.isActiveCapture,
                              !viewModel.state.isLockedCapture,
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
        .accessibilityLabel(
            isConnecting
                ? "Starting microphone"
                : (isLockedRecording ? "Stop recording" : (isRecording ? "Recording" : "Tap or hold to dictate"))
        )
        .accessibilityAddTraits(.isButton)
    }

    // MARK: - Physical Rocker Switch (Hands-Free / Finish)

    private var lockCompactSwitch: some View {
        Button(action: viewModel.toggleHandsFreeLock) {
            HStack(spacing: 4) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 9.5, weight: .bold))
                Text("LOCK")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
            }
            .foregroundStyle(palette.keyInk)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                ZStack {
                    Capsule()
                        .fill(palette.keyLip)
                        .offset(y: 2)
                    Capsule()
                        .fill(palette.keyGradient)
                        .overlay(Capsule().strokeBorder(palette.cardBorder, lineWidth: 0.75))
                }
            )
            .padding(.bottom, 2)
        }
        .buttonStyle(.plain)
    }

    private var handsFreeRockerSwitch: some View {
        let isConnectingLocked = viewModel.state == .connecting(locked: true)
        let isLockedRecording = viewModel.state.isLockedRecording
        let isProcessing = viewModel.state.isProcessing

        let lampColor: Color = {
            if isLockedRecording { return palette.accentForeground }
            if isConnectingLocked { return palette.ledAmber }
            return palette.inkTertiary.opacity(0.45)
        }()

        let labelText: String = {
            if isLockedRecording { return "FINISH" }
            if isConnectingLocked { return "LOCKED" }
            if isProcessing { return "WORKING" }
            return "HANDS-FREE"
        }()

        return Button(action: viewModel.toggleHandsFreeLock) {
            VStack(spacing: 6) {
                Capsule(style: .continuous)
                    .fill(lampColor)
                    .frame(width: 22, height: 4)
                    .shadow(
                        color: (isLockedRecording || isConnectingLocked) ? lampColor.opacity(0.85) : .clear,
                        radius: 4
                    )

                Text(labelText)
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .tracking(0.5)
                    .foregroundStyle(isLockedRecording ? palette.accentForeground : palette.keyInk)
                    .lineLimit(1)
            }
            .frame(width: 84, height: 54)
            .background(
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(isLockedRecording ? palette.accentDeep : palette.keyLip)
                        .offset(y: 3)

                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(isLockedRecording ? palette.accentGradient : palette.keyGradient)
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(
                                    LinearGradient(
                                        colors: [
                                            Color.white.opacity(isLockedRecording ? 0.45 : (palette.isLightChassis ? 0.85 : 0.2)),
                                            .clear,
                                        ],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    ),
                                    lineWidth: 1
                                )
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(
                                    isConnectingLocked ? palette.ledAmber.opacity(0.85) : palette.cardBorder,
                                    lineWidth: isConnectingLocked ? 1.4 : 0.75
                                )
                        )
                }
            )
            .shadow(
                color: isLockedRecording
                    ? palette.accent.opacity(0.35)
                    : Color.black.opacity(palette.isLightChassis ? 0.12 : 0.30),
                radius: isLockedRecording ? 10 : 4,
                y: 3
            )
            .padding(.bottom, 3)
        }
        .buttonStyle(.plain)
        .disabled(isProcessing)
        .opacity(isProcessing ? 0.5 : 1.0)
        .accessibilityLabel(isLockedRecording ? "Finish hands-free dictation" : (isConnectingLocked ? "Cancel hands-free startup" : "Start hands-free dictation"))
    }

    // MARK: - Setup Prompt Card

    private func setupPromptCard(_ issue: KeyboardViewModel.SetupIssue) -> some View {
        let card = VStack(spacing: 7) {
            HStack(spacing: 8) {
                KeyboardLED(color: palette.ledAmber, size: 8)
                Text(issue.badgeText.uppercased())
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
            }

            Text(issue.guidanceText)
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(Color.white.opacity(0.76))
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)

            if case .missingAPIKeys = issue {
                HStack(spacing: 4) {
                    Text("OPEN CLEAR DICTATION")
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 10, weight: .bold))
                }
                .foregroundStyle(palette.accentHighlight)
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(palette.oledBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(palette.oledBorder, lineWidth: 1)
                )
        )
        .padding(.horizontal, 6)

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

    // MARK: - Bottom Mechanical Keycap Row

    private var bottomMechanicalRow: some View {
        HStack(spacing: 6) {
            if viewModel.needsInputModeSwitchKey {
                MechanicalKeyButton(
                    systemImage: "globe",
                    accessibilityLabel: "Next keyboard",
                    width: 44,
                    isDark: true,
                    palette: palette,
                    action: viewModel.advanceToNextInputMode
                )
            }

            if viewModel.canUndoLastDictation {
                Button(action: viewModel.undoLastDictation) {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.system(size: 11.5, weight: .bold))
                        Text("UNDO")
                            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    }
                    .foregroundStyle(palette.accent)
                    .padding(.horizontal, 11)
                    .frame(height: 39)
                    .background(
                        ZStack {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(palette.keyLip)
                                .offset(y: 3)
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(palette.keyGradient)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(palette.topBevelHighlight.opacity(palette.isLightChassis ? 0.85 : 0.2), lineWidth: 0.8)
                                )
                        }
                    )
                    .padding(.bottom, 3)
                }
                .buttonStyle(.plain)
                .transition(.opacity.combined(with: .scale(scale: 0.92)))
                .accessibilityLabel("Undo last dictation")
            }

            Button(action: viewModel.insertSpace) {
                Text("space")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(palette.keyInk)
                    .frame(maxWidth: .infinity)
                    .frame(height: 39)
                    .background(
                        ZStack {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(palette.keyLip)
                                .offset(y: 3)
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(palette.keyGradient)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(palette.topBevelHighlight.opacity(palette.isLightChassis ? 0.85 : 0.2), lineWidth: 0.8)
                                )
                        }
                    )
                    .padding(.bottom, 3)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Space")

            MechanicalKeyButton(
                systemImage: "return",
                accessibilityLabel: "Return",
                width: 48,
                isDark: true,
                palette: palette,
                action: viewModel.insertReturn
            )

            RepeatingMechanicalBackspaceKey(
                palette: palette,
                onDelete: { isRepeat in
                    viewModel.deleteBackward(withHaptic: !isRepeat)
                }
            )
            .frame(width: 50, height: 42)
        }
        .animation(.easeInOut(duration: 0.16), value: viewModel.canUndoLastDictation)
    }

    private static func formattedElapsed(since start: Date, now: Date) -> String {
        let totalSeconds = max(0, Int(now.timeIntervalSince(start)))
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}

// MARK: - Tactile Hardware Subcomponents

private struct KeyboardLED: View {
    let color: Color
    var size: CGFloat = 7

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .shadow(color: color.opacity(0.8), radius: 4)
    }
}

private struct PulsingKeyboardLED: View {
    let color: Color
    var size: CGFloat = 7

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 15.0)) { timeline in
            let pulse = (sin(timeline.date.timeIntervalSinceReferenceDate * 5.2) + 1) * 0.5
            Circle()
                .fill(color)
                .frame(width: size, height: size)
                .opacity(0.45 + pulse * 0.55)
                .shadow(color: color.opacity(0.4 + pulse * 0.5), radius: 5)
        }
    }
}

private struct SpeakerGrilleDots: View {
    let dotColor: Color
    let highlightColor: Color

    var body: some View {
        VStack(spacing: 5.5) {
            ForEach(0..<4, id: \.self) { _ in
                HStack(spacing: 5.5) {
                    ForEach(0..<5, id: \.self) { _ in
                        Circle()
                            .fill(dotColor)
                            .frame(width: 4.5, height: 4.5)
                            .shadow(color: highlightColor.opacity(0.75), radius: 0.3, y: 0.6)
                    }
                }
            }
        }
    }
}

private struct TactileLEDMeter: View {
    let levels: [Float]
    let accent: Color
    let accentHighlight: Color
    let oledBackground: Color
    let topHighlight: Color
    let isLightChassis: Bool

    var body: some View {
        HStack(spacing: 3.5) {
            ForEach(Array(levels.enumerated()), id: \.offset) { index, level in
                let ratio = Double(index) / Double(max(levels.count - 1, 1))
                let taper = 0.55 + ratio * 0.45
                let barHeight = 6 + CGFloat(min(max(level, 0.1), 1.0)) * 28 * CGFloat(taper)
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [accentHighlight, accent],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(width: 3.5, height: barHeight)
                    .shadow(color: accent.opacity(0.65), radius: 3)
            }
        }
        .frame(width: 78, height: 44)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(oledBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.8)
                )
        )
        .shadow(color: topHighlight.opacity(isLightChassis ? 0.7 : 0.2), radius: 0.5, y: 1)
        .animation(.easeOut(duration: 0.09), value: levels)
    }
}

private struct TactileScannerLEDs: View {
    let accent: Color
    let oledBackground: Color
    let topHighlight: Color
    let isLightChassis: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24.0)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate * 4.5
            HStack(spacing: 5) {
                ForEach(0..<5, id: \.self) { index in
                    let wave = (sin(t + Double(index) * 0.75) + 1) * 0.5
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(accent)
                        .opacity(0.28 + wave * 0.72)
                        .frame(width: 4.5, height: 8 + CGFloat(wave) * 16)
                        .shadow(color: accent.opacity(wave * 0.65), radius: 4)
                }
            }
            .frame(width: 78, height: 34)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(oledBackground)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.8)
                    )
            )
            .shadow(color: topHighlight.opacity(isLightChassis ? 0.7 : 0.2), radius: 0.5, y: 1)
        }
    }
}

private struct RotatingHardwareRing: View {
    let size: CGFloat
    let color: Color

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
            let angle = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2.2) / 2.2 * 360.0
            Circle()
                .stroke(
                    color.opacity(0.9),
                    style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [8, 6])
                )
                .frame(width: size, height: size)
                .rotationEffect(.degrees(angle))
        }
    }
}

private struct MechanicalKeyButton: View {
    let systemImage: String
    let accessibilityLabel: String
    let width: CGFloat
    let isDark: Bool
    let palette: TactilePalette
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(isDark ? palette.darkKeyInk : palette.keyInk)
                .frame(width: width, height: 39)
                .background(
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(isDark ? palette.darkKeyLip : palette.keyLip)
                            .offset(y: 3)
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(isDark ? palette.darkKeyGradient : palette.keyGradient)
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(
                                        Color.white.opacity(isDark ? 0.14 : (palette.isLightChassis ? 0.8 : 0.18)),
                                        lineWidth: 0.8
                                    )
                            )
                    }
                )
                .padding(.bottom, 3)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
    }
}

private struct RepeatingMechanicalBackspaceKey: View {
    let palette: TactilePalette
    let onDelete: (_ isRepeat: Bool) -> Void

    @State private var isPressed = false
    @State private var repeatTask: Task<Void, Never>?

    var body: some View {
        Image(systemName: isPressed ? "delete.left.fill" : "delete.left")
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(palette.darkKeyInk)
            .frame(maxWidth: .infinity)
            .frame(height: 39)
            .background(
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(palette.darkKeyLip)
                        .offset(y: isPressed ? 1 : 3)
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(palette.darkKeyGradient)
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8)
                        )
                        .offset(y: isPressed ? 2 : 0)
                }
            )
            .padding(.bottom, 3)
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
