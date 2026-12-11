import SwiftUI

/// A single pen stroke. New syllables lift the loops at the center and travel
/// out toward both ends. Draw the returning arcs first so the ink crosses itself.
struct VoiceTrace: View {
    enum Phase {
        case resting, listening, processing
    }

    var phase: Phase = .resting
    var levels: [Float] = []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var sampleTime = Date.now

    var body: some View {
        Group {
            if phase == .resting || reduceMotion {
                trace(time: 0, fraction: 1)
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30)) { tick in
                    trace(
                        time: tick.date.timeIntervalSinceReferenceDate,
                        fraction: min(1, max(0, tick.date.timeIntervalSince(sampleTime) / 0.1))
                    )
                }
                .onChange(of: levels) { sampleTime = .now }
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    private func trace(time: Double, fraction: Double) -> some View {
        let dark = colorScheme == .dark
        let colors: [Color] = dark
            ? [Color(red: 0.30, green: 0.73, blue: 1), Color(red: 0.50, green: 1, blue: 0.91),
               Color(red: 0.81, green: 0.97, blue: 1), Color(red: 0.51, green: 0.73, blue: 1),
               Color(red: 0.72, green: 0.60, blue: 1)]
            : [Color(red: 0.05, green: 0.29, blue: 0.71), Color(red: 0, green: 0.42, blue: 0.46),
               Color(red: 0.14, green: 0.27, blue: 0.65), Color(red: 0.37, green: 0.20, blue: 0.70)]
        return Canvas { context, size in
            guard size.width > 8, size.height > 4 else { return }
            let large = size.height > 64
            let width = size.width
            let mid = size.height / 2
            let loops = max(8, min(92, Int(width / (large ? 5.4 : 4.0))))
            let pitch = width / Double(loops)
            let travel = time * (phase == .processing ? -1.7 : 1.2)
            let shift = travel - floor(travel)
            var back = Path()
            var front = Path()
            var previous = CGPoint.zero
            var previousRadius = 0.0

            for index in -1...loops {
                let x = (Double(index) + shift) * pitch
                let u = min(1, max(0, x / width))
                let height = amplitude(at: u, time: time, fraction: fraction) * (mid - 1)
                let slant = height * (0.28 + 0.35 * cos(7 * u + time * 1.8))
                let radius = min(pitch * 3, height * 0.33)
                let top = CGPoint(x: x + slant, y: mid - height)
                let bottom = CGPoint(x: x - slant, y: mid + height)
                if index > -1 {
                    front.addCurve(to: top,
                                   control1: CGPoint(x: previous.x - previousRadius, y: previous.y),
                                   control2: CGPoint(x: top.x - radius, y: top.y))
                }
                back.move(to: top)
                back.addCurve(to: bottom,
                              control1: CGPoint(x: top.x + radius, y: top.y),
                              control2: CGPoint(x: bottom.x + radius, y: bottom.y))
                front.move(to: bottom)
                previous = bottom
                previousRadius = radius
            }

            let ink = GraphicsContext.Shading.linearGradient(Gradient(colors: colors),
                startPoint: .zero, endPoint: CGPoint(x: width, y: 0))
            let stroke = StrokeStyle(lineWidth: large ? 1.12 : 1.28, lineCap: .round)
            context.opacity = dark ? 0.40 : 0.32
            context.stroke(back, with: ink, style: stroke)
            context.opacity = 1
            context.stroke(front, with: ink, style: stroke)
        }
        .mask(LinearGradient(stops: [
            .init(color: .clear, location: 0), .init(color: .white, location: 0.12),
            .init(color: .white, location: 0.88), .init(color: .clear, location: 1)
        ], startPoint: .leading, endPoint: .trailing))
    }

    private func amplitude(at u: Double, time: Double, fraction: Double) -> Double {
        let envelope = sin(.pi * u)
        switch phase {
        case .resting:
            // Three unequal strokes, like the downstrokes in a handwritten word.
            return envelope * (0.10 + 0.58 * bell(u, center: 0.26, width: 0.092)
                + 0.87 * bell(u, center: 0.49, width: 0.103)
                + 0.53 * bell(u, center: 0.73, width: 0.084))
        case .listening:
            let age = abs(u - 0.5) * 17
            let level = Self.energy(levels, age: age, fraction: fraction)
            return envelope * (0.065 + 0.93 * level)
        case .processing:
            let focus = 0.5 + 0.34 * sin(time * 3.2)
            return envelope * (0.09 + 0.45 * bell(u, center: focus, width: 0.15))
        }
    }

    private func bell(_ x: Double, center: Double, width: Double) -> Double {
        let distance = (x - center) / width
        return exp(-distance * distance)
    }

    // The input is a rolling buffer of compressed peaks, oldest first, at 10 Hz.
    // Interpolate across the most recent sample instead of snapping every 100 ms.
    static func energy(_ levels: [Float], age: Double, fraction: Double) -> Double {
        guard !levels.isEmpty else { return 0 }
        let last = levels.count - 1
        let position = min(Double(last), max(0, Double(last) - age - 1 + fraction))
        let lower = Int(position)
        let a = Double(levels[lower])
        let b = Double(levels[min(lower + 1, last)])
        let signal = a + (b - a) * (position - Double(lower))
        return min(1, max(0, (signal - 0.08) * 1.9))
    }
}
