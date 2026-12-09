// Compact, plain Dictation Bar adapted from Hex's KeyboardSurface baseline
// (https://github.com/anomalyco/hex — MIT License).

import ClearDictationKit
import SwiftUI

struct DictationKeyboardView: View {
    let viewModel: KeyboardViewModel

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var showStyleTray = false
    @State private var isPressingDictate = false

    private static let topBarHeight: CGFloat = 40
    private static let wellHeight: CGFloat = 44
    private static let controlHeight: CGFloat = 34
    private static let dictateHeight: CGFloat = 36
    private static let wellInset: CGFloat = 5
    private static let cancelWidth: CGFloat = 34
    private static let doneWidth: CGFloat = 66
    private static let keyHeight: CGFloat = 42
    private static let sideInset: CGFloat = 12

    private var palette: KeyboardChromePalette {
        KeyboardChromePalette(isDark: colorScheme == .dark)
    }

    private var isStageActive: Bool {
        viewModel.state.isActiveCapture || viewModel.state.isProcessing
    }

    var body: some View {
        VStack(spacing: 4) {
            topBar
            primaryStage
                .padding(.horizontal, Self.sideInset)
            utilityRow
                .padding(.horizontal, Self.sideInset)
        }
        .padding(.top, 4)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.clear)
    }

    // MARK: - Top Bar (40 pt, Hex-style status + inline Style chip tray)

    private var topBar: some View {
        let p = palette
        return ZStack {
            defaultTopBar(palette: p)
                .opacity(showStyleTray ? 0 : 1)
                .allowsHitTesting(!showStyleTray)

            styleTrayBar(palette: p)
                .opacity(showStyleTray ? 1 : 0)
                .allowsHitTesting(showStyleTray)
        }
        .frame(height: Self.topBarHeight)
        .animation(reduceMotion ? .easeInOut(duration: 0.16) : .spring(duration: 0.24, bounce: 0), value: showStyleTray)
    }

    private func defaultTopBar(palette p: KeyboardChromePalette) -> some View {
        HStack(spacing: 8) {
            Button {
                if viewModel.setupIssue != nil {
                    viewModel.openCompanionSettings()
                } else if !isStageActive {
                    viewModel.toggleHandsFreeLock()
                }
            } label: {
                Image(systemName: "waveform")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(isStageActive && p.isDark ? p.warmPearl : p.textBase)
                    .frame(width: 26, height: 26, alignment: .leading)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(viewModel.setupIssue != nil ? "Set up Clear Dictation" : "Dictate")

            leadingStatus(palette: p)

            Spacer(minLength: 4)

            trailingActions(palette: p)
        }
        .padding(.horizontal, Self.sideInset)
        .frame(height: Self.topBarHeight)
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
                        Text(issue.badgeText)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(p.textBase)
                            .lineLimit(1)
                    }
                }
                .buttonStyle(.plain)
            } else {
                Text("Ready")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(p.textMuted)
                    .lineLimit(1)
            }

        case .connecting:
            Text("Starting…")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(p.textMuted)
                .lineLimit(1)

        case .recording(let startedAt, _, _):
            TimelineView(.periodic(from: startedAt, by: 0.25)) { context in
                let elapsed = max(0, Int(context.date.timeIntervalSince(startedAt)))
                HStack(spacing: 6) {
                    Circle()
                        .fill(p.danger)
                        .frame(width: 6, height: 6)
                    Text(String(format: "%d:%02d", elapsed / 60, elapsed % 60))
                        .font(.system(size: 13, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(p.textBase)
                }
            }

        case .transcribing:
            Text("Transcribing…")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(p.textMuted)
                .lineLimit(1)

        case .cleaningUp:
            Text("Cleaning up…")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(p.textMuted)
                .lineLimit(1)

        case .inserted(let preview):
            HStack(spacing: 5) {
                Circle()
                    .fill(p.success)
                    .frame(width: 6, height: 6)
                Text(preview.hasPrefix("OFFLINE RAW") ? "Inserted offline" : "Inserted")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(p.textMuted)
                    .lineLimit(1)
            }

        case .error(let message):
            Text(message)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(p.danger)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    @ViewBuilder
    private func trailingActions(palette p: KeyboardChromePalette) -> some View {
        if case .error = viewModel.state {
            HStack(spacing: 6) {
                if viewModel.canRetryLastCapture {
                    Button {
                        viewModel.retryLastDictation()
                    } label: {
                        Text("Retry")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(p.textBase)
                            .padding(.horizontal, 10)
                            .frame(height: 26)
                            .background(p.chipActiveFill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    viewModel.dismissError()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(p.textMuted)
                        .frame(width: 26, height: 26)
                        .background(p.chipIdleFill, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss error")
            }
        } else {
            HStack(spacing: 6) {
                if viewModel.heldDictation != nil && !isStageActive {
                    Button {
                        viewModel.insertHeldDictation()
                    } label: {
                        Text("Paste")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(p.textBase)
                            .padding(.horizontal, 10)
                            .frame(height: 26)
                            .background(p.chipActiveFill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                } else if viewModel.canUndoLastDictation && !isStageActive {
                    Button {
                        viewModel.undoLastDictation()
                    } label: {
                        Text("Undo")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(p.textMuted)
                            .padding(.horizontal, 9)
                            .frame(height: 26)
                            .background(p.chipIdleFill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                if viewModel.config.transcriptionEngine.supportsStylePresets {
                    Button {
                        showStyleTray = true
                    } label: {
                        HStack(spacing: 4) {
                            Text(viewModel.config.style.displayName)
                                .font(.system(size: 13, weight: .medium))
                                .lineLimit(1)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(p.textMuted)
                        }
                        .foregroundStyle(p.textMuted)
                        .padding(.horizontal, 8)
                        .frame(height: 26)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Style: \(viewModel.config.style.displayName)")
                } else {
                    Text("Smart")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(p.textMuted)
                        .padding(.horizontal, 8)
                        .frame(height: 26)
                }
            }
        }
    }

    private func styleTrayBar(palette p: KeyboardChromePalette) -> some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(DictationStyle.allCases) { style in
                        let active = viewModel.config.style == style
                        Button {
                            viewModel.selectStyle(style)
                            showStyleTray = false
                        } label: {
                            Text(style.displayName)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(active ? p.textBase : p.textMuted)
                                .padding(.horizontal, 10)
                                .frame(height: 26)
                                .background(active ? p.chipActiveFill : p.chipIdleFill, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.leading, Self.sideInset)
                .padding(.trailing, 4)
            }

            Button {
                showStyleTray = false
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(p.textMuted)
                    .frame(width: 26, height: 26)
                    .background(p.chipIdleFill, in: Circle())
            }
            .buttonStyle(.plain)
            .padding(.trailing, Self.sideInset)
            .accessibilityLabel("Close styles")
        }
        .frame(height: Self.topBarHeight)
    }

    // MARK: - Primary 44 pt Recessed Stage Well (Hex Dictate Bar)

    private var primaryStage: some View {
        let p = palette
        let showConnecting = viewModel.state.isConnecting
        let showRecording = viewModel.state.isRecording
        let showProcessing = viewModel.state.isProcessing
        let showCancel = showConnecting || showRecording || showProcessing
        let showIdle = !showCancel
        let hasSetupIssue = viewModel.setupIssue != nil

        let triggerTitle = hasSetupIssue ? "Set up" : "Dictate"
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
                        .strokeBorder(p.wellBorder, lineWidth: 1)
                )

            // Calm dot-matrix waveform (pure SwiftUI Canvas — zero Metal overhead)
            HexDotBarCanvas(
                levels: viewModel.recentAudioLevels,
                isDark: p.isDark,
                isRecording: showRecording,
                isProcessing: showProcessing || showConnecting,
                leadingInset: leadInset,
                trailingInset: trailInset
            )
            .clipShape(Capsule())
            .allowsHitTesting(false)

            // Active controls: Cancel (left) and Spinner / Done (right)
            if showCancel {
                HStack(spacing: 0) {
                    Button {
                        viewModel.cancelActiveOperation()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(p.textMuted)
                            .frame(width: Self.cancelWidth, height: Self.controlHeight)
                            .background(p.controlSubtleFill, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Cancel")

                    Spacer(minLength: 0)

                    if showConnecting {
                        ProgressView()
                            .controlSize(.small)
                            .frame(width: Self.doneWidth, height: Self.controlHeight)
                    } else if showRecording {
                        Button {
                            viewModel.toggleHandsFreeLock()
                        } label: {
                            Text("Done")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(p.textBase)
                                .frame(width: Self.doneWidth, height: Self.controlHeight)
                                .background(p.controlProminentFill, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Done")
                    }
                }
                .padding(.horizontal, Self.wellInset)
            }

            // Idle trigger: tap to start/stop OR hold to talk & release to finish
            if showIdle {
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    HStack(spacing: 6) {
                        Image(systemName: hasSetupIssue ? "arrow.up.forward.app.fill" : "mic.fill")
                            .font(.system(size: hasSetupIssue ? 13 : 14, weight: .medium))
                            .foregroundStyle(p.textMuted)
                        Text(triggerTitle)
                            .font(.system(size: 15, weight: .semibold))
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
                        .onChanged { _ in
                            guard !isPressingDictate else { return }
                            isPressingDictate = true
                            if hasSetupIssue {
                                viewModel.openCompanionSettings()
                            } else {
                                viewModel.beginHoldToTalk()
                            }
                        }
                        .onEnded { _ in
                            guard isPressingDictate else { return }
                            isPressingDictate = false
                            if !hasSetupIssue {
                                viewModel.endHoldToTalk()
                            }
                        }
                )
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel(triggerTitle)
            }
        }
        .frame(height: Self.wellHeight)
        .clipShape(Capsule())
    }

    // MARK: - Bottom Utility Row (42 pt native-style keycaps)

    private var utilityRow: some View {
        let p = palette
        return HStack(spacing: 6) {
            if viewModel.needsInputModeSwitchKey {
                Button {
                    viewModel.advanceToNextInputMode()
                } label: {
                    Image(systemName: "globe")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(p.textBase)
                        .frame(width: 44, height: Self.keyHeight)
                }
                .buttonStyle(PlainKeycapStyle(palette: p))
                .accessibilityLabel("Next keyboard")
            }

            Button {
                viewModel.insertSpace()
            } label: {
                Text("space")
                    .font(.system(size: 15, weight: .regular))
                    .foregroundStyle(p.textMuted)
                    .frame(maxWidth: .infinity)
                    .frame(height: Self.keyHeight)
            }
            .buttonStyle(PlainKeycapStyle(palette: p))
            .accessibilityLabel("Space")

            Button {
                viewModel.insertReturn()
            } label: {
                Image(systemName: "return")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(p.textBase)
                    .frame(width: 56, height: Self.keyHeight)
            }
            .buttonStyle(PlainKeycapStyle(palette: p))
            .accessibilityLabel("Return")

            RepeatingBackspaceKey(palette: p, height: Self.keyHeight) {
                viewModel.deleteBackward()
            }
        }
        .frame(height: Self.keyHeight)
    }
}

// MARK: - System-Adaptive Keyboard Chrome Palette (Hex baseline)

private struct KeyboardChromePalette {
    let isDark: Bool

    var textBase: Color {
        isDark
            ? Color.white.opacity(0.94)
            : Color(red: 0x14 / 255.0, green: 0x16 / 255.0, blue: 0x1B / 255.0)
    }

    var textMuted: Color {
        isDark
            ? Color.white.opacity(0.56)
            : Color(red: 0x4E / 255.0, green: 0x54 / 255.0, blue: 0x61 / 255.0)
    }

    var warmPearl: Color {
        Color(red: 0.96, green: 0.94, blue: 0.89)
    }

    var danger: Color { Color(red: 0xE5 / 255.0, green: 0x4D / 255.0, blue: 0x42 / 255.0) }
    var warning: Color { Color(red: 0xFF / 255.0, green: 0x95 / 255.0, blue: 0x00 / 255.0) }
    var success: Color { Color(red: 0x34 / 255.0, green: 0xC7 / 255.0, blue: 0x59 / 255.0) }

    var chipIdleFill: Color {
        isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.055)
    }

    var chipActiveFill: Color {
        isDark ? Color.white.opacity(0.16) : Color.black.opacity(0.12)
    }

    var wellFill: Color {
        isDark ? Color.black.opacity(0.24) : Color.black.opacity(0.05)
    }

    var wellBorder: Color {
        isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.06)
    }

    var controlSubtleFill: Color {
        isDark ? Color.white.opacity(0.085) : Color.black.opacity(0.065)
    }

    var controlProminentFill: Color {
        isDark ? Color.white.opacity(0.15) : Color.black.opacity(0.11)
    }

    var idleTriggerFill: Color {
        isDark ? Color.white.opacity(0.09) : Color.black.opacity(0.07)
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

private struct PlainKeycapStyle: ButtonStyle {
    let palette: KeyboardChromePalette

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                configuration.isPressed ? palette.keyPressedFill : palette.keyFill,
                in: RoundedRectangle(cornerRadius: 8.5, style: .continuous)
            )
            .shadow(color: palette.keyShadow, radius: 0.5, x: 0, y: 1)
            .contentShape(RoundedRectangle(cornerRadius: 8.5, style: .continuous))
    }
}

private struct RepeatingBackspaceKey: View {
    let palette: KeyboardChromePalette
    let height: CGFloat
    let onDelete: () -> Void

    @State private var isPressing = false
    @State private var repeatTask: Task<Void, Never>?

    var body: some View {
        Image(systemName: "delete.left")
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(palette.textBase)
            .frame(width: 44, height: height)
            .background(
                isPressing ? palette.keyPressedFill : palette.keyFill,
                in: RoundedRectangle(cornerRadius: 8.5, style: .continuous)
            )
            .shadow(color: palette.keyShadow, radius: 0.5, x: 0, y: 1)
            .contentShape(RoundedRectangle(cornerRadius: 8.5, style: .continuous))
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard !isPressing else { return }
                        isPressing = true
                        onDelete()
                        repeatTask = Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(360))
                            while !Task.isCancelled {
                                onDelete()
                                try? await Task.sleep(for: .milliseconds(75))
                            }
                        }
                    }
                    .onEnded { _ in
                        isPressing = false
                        repeatTask?.cancel()
                        repeatTask = nil
                    }
            )
            .accessibilityLabel("Delete")
    }
}

/// Subtle braided dot-matrix bar matching Hex's resting & reactive Dot Scope look
/// using pure SwiftUI Canvas (zero Metal / GPU overhead inside the keyboard extension).
private struct HexDotBarCanvas: View {
    let levels: [Float]
    let isDark: Bool
    let isRecording: Bool
    let isProcessing: Bool
    let leadingInset: CGFloat
    let trailingInset: CGFloat

    private static let pitch: Double = 3.8
    private static let rows = 9

    var body: some View {
        if isRecording || isProcessing {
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
        let tint: (r: Double, g: Double, b: Double) = isDark
            ? (0.93, 0.91, 0.86)
            : (0.45, 0.42, 0.36)

        return Canvas { context, size in
            let firstX = lead + 6
            let lastX = Double(size.width) - trail - 6
            let span = lastX - firstX
            guard span > Self.pitch * 3, size.height > 8 else { return }

            let columns = max(4, Int((span / Self.pitch).rounded(.down)) + 1)
            let midY = Double(size.height) * 0.5
            let halfRows = Double(Self.rows - 1) * 0.5
            let levelAvg = Double(levels.suffix(6).reduce(0, +)) / Double(max(1, min(6, levels.count)))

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
                    let baseAlpha = isRecording ? 0.86 : (isProcessing ? 0.62 : 0.34)
                    let alpha = (0.04 + baseAlpha * lit) * edgeFade
                    guard alpha > 0.025 else { continue }
                    let radius = 0.75 + 0.55 * lit
                    let cy = midY + (Double(row) - halfRows) * Self.pitch
                    let rect = CGRect(x: x - radius, y: cy - radius, width: radius * 2, height: radius * 2)
                    context.fill(
                        Path(ellipseIn: rect),
                        with: .color(Color(red: tint.r, green: tint.g, blue: tint.b, opacity: alpha))
                    )
                }
            }
        }
    }
}
