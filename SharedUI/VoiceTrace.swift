import SwiftUI

/// A bright edge and two fans of silver strands respond to each syllable.
struct VoiceTrace: View {
    enum Phase {
        case resting, listening, processing
    }

    var phase: Phase = .resting
    var levels: [Float] = []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var timing = LevelTiming()

    // The first audible level is already a full peak. Interpolate only subsequent
    // readings at the keyboard's two independent peaks per 100 ms PCM chunk.
    struct LevelTiming {
        private var hasPeak = false
        private var sampleTime: Date?

        mutating func receive(_ level: Float, at date: Date) {
            if hasPeak {
                sampleTime = date
            } else if level > 0 {
                hasPeak = true
            }
        }

        func fraction(at date: Date) -> Double {
            guard let sampleTime else { return 1 }
            return min(1, max(0, date.timeIntervalSince(sampleTime) / 0.05))
        }
    }

    var body: some View {
        Group {
            if phase == .resting || reduceMotion {
                trace(time: 0, fraction: 1)
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30)) { tick in
                    trace(
                        time: tick.date.timeIntervalSinceReferenceDate,
                        fraction: timing.fraction(at: tick.date)
                    )
                }
                .onChange(of: levels, initial: true) {
                    timing.receive(levels.last ?? 0, at: .now)
                }
                .onChange(of: phase) {
                    if phase != .listening { timing = LevelTiming() }
                }
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    private func trace(time: Double, fraction: Double) -> some View {
        // A keyboard extension can resume with Canvas still blank even as its draw
        // closure runs. Keep the strokes as ordinary SwiftUI paths across host changes.
        GeometryReader { proxy in
            let size = proxy.size
            if size.width > 8, size.height > 4 {
                let dark = colorScheme == .dark
                let large = size.height > 64
                let strands = strands(in: size, time: time, fraction: fraction, dark: dark)
                ZStack {
                    if dark {
                        ZStack {
                            ForEach(strands) { strand in
                                strand.path.stroke(strand.ink, lineWidth: large ? 6 : 2.7)
                                    .opacity(strand.alpha)
                            }
                        }
                        .blur(radius: large ? 5 : 2.3)
                        .opacity(0.40)
                    }
                    ForEach(strands) { strand in
                        strand.path.stroke(strand.ink, lineWidth: strand.width)
                            .opacity(strand.alpha)
                    }
                }
            }
        }
        .mask(LinearGradient(stops: [
            .init(color: .clear, location: 0), .init(color: .white, location: 0.14),
            .init(color: .white, location: 0.86), .init(color: .clear, location: 1)
        ], startPoint: .leading, endPoint: .trailing))
    }

    private struct Strand: Identifiable {
        let id: Int
        let path: Path
        let ink: LinearGradient
        let alpha: Double
        let width: CGFloat
    }

    private func strands(in size: CGSize, time: Double, fraction: Double, dark: Bool) -> [Strand] {
        let large = size.height > 64
        let depth = large ? 7 : 4
        let count = large ? 100 : 68
        let samples = (0...count).map { column in
            contours(at: Double(column) / Double(count), time: time, fraction: fraction)
        }
        // Paint from the outside in so the bright center stays crisp at crossings.
        let order = (1...depth).reversed().flatMap { [-$0, $0] } + [0]
        return order.map { index in
            let offset = Double(index) / Double(depth)
            let gradient = Ink.gradient(offset: offset, dark: dark)
            return Strand(
                id: index,
                path: Self.strand(samples, offset: offset, size: size),
                ink: LinearGradient(gradient: gradient, startPoint: .leading, endPoint: .trailing),
                alpha: index == 0 ? 1 : (0.78 - 0.32 * abs(offset)),
                width: index == 0 ? (large ? 1.85 : 1.25) : (large ? 1.05 : 0.68)
            )
        }
    }

    private struct Ink {
        // Stagger highlights across the fans and invert them for a light keyboard.
        static let center = Ink([0.46, 0.93, 1, 1, 1, 0.93, 0.46])
        static let upper = Ink([0.32, 0.95, 0.42, 0.84, 0.48, 0.91, 0.32])
        static let lower = Ink([0.26, 0.44, 0.88, 0.39, 0.97, 0.44, 0.26])

        let onDark: Gradient
        let onLight: Gradient

        init(_ values: [Double]) {
            onDark = Gradient(colors: values.map { Color(white: $0) })
            onLight = Gradient(colors: values.map { Color(white: 1 - $0) })
        }

        static func gradient(offset: Double, dark: Bool) -> Gradient {
            let ink = offset == 0 ? center : (offset < 0 ? upper : lower)
            return dark ? ink.onDark : ink.onLight
        }
    }

    private static func strand(_ samples: [SIMD3<Double>], offset: Double, size: CGSize) -> Path {
        let mid = size.height / 2
        let step = size.width / Double(samples.count - 1)
        var path = Path()
        var previous = CGPoint(x: 0, y: mid)
        path.move(to: previous)
        for (index, sample) in samples.enumerated() {
            let edge = offset < 0 ? sample.x : sample.z
            let value = sample.y + (edge - sample.y) * abs(offset)
            let point = CGPoint(x: Double(index) * step, y: mid - value * (mid - 1))
            path.addQuadCurve(to: CGPoint(x: (point.x + previous.x) / 2, y: (point.y + previous.y) / 2),
                              control: previous)
            previous = point
        }
        path.addLine(to: previous)
        return path
    }

    // Each coordinate is a signed displacement from the baseline. Crossing the
    // leading edge reverses the order of the strands without swapping their highlights.
    private func contours(at x: Double, time: Double, fraction: Double) -> SIMD3<Double> {
        let fade = min(1, 5 * min(x, 1 - x))
        switch phase {
        case .resting:
            func peak(_ center: Double, _ width: Double) -> Double {
                let distance = (x - center) / width
                return exp(-distance * distance)
            }
            let upper = 0.94 * peak(0.26, 0.046) - 0.50 * peak(0.37, 0.05)
                + 0.71 * peak(0.515, 0.042) - 0.46 * peak(0.63, 0.04)
                + 0.73 * peak(0.69, 0.062) - 0.12 * peak(0.83, 0.07)
            let lead = -0.22 * peak(0.15, 0.035) + 0.12 * peak(0.38, 0.055)
                - 0.41 * peak(0.47, 0.04) + 0.49 * peak(0.553, 0.037)
                - 0.46 * peak(0.604, 0.037) + 0.39 * peak(0.71, 0.043)
                - 0.79 * peak(0.81, 0.041) + 0.15 * peak(0.89, 0.036)
            let lower = 0.67 * peak(0.21, 0.045) - 0.39 * peak(0.31, 0.049)
                + 0.32 * peak(0.37, 0.039) - 0.82 * peak(0.45, 0.04)
                + 0.28 * peak(0.58, 0.05) - 0.38 * peak(0.68, 0.048)
                + 0.32 * peak(0.80, 0.09)
            return SIMD3(upper, lead, lower) * fade

        case .listening:
            let age = abs(x - 0.5) * 17
            let level = Self.energy(levels, age: age, fraction: fraction)
            let angle = 2 * Double.pi * x
            let wave = SIMD3(
                sin(3.9 * angle + 3.1 * time),
                sin(4.6 * angle - 3.8 * time + sin(2 * angle + time)) * 0.76,
                cos(3.2 * angle - 2.6 * time) * 0.87
            )
            return wave * (fade * Self.listeningAmplitude(for: level))

        case .processing:
            let delta = x - (0.5 + 0.33 * sin(time * 3.2))
            let angle = 24 * delta
            return SIMD3(sin(angle - 1), sin(angle), sin(angle + 1))
                * (fade * 0.42 * exp(-delta * delta * 38))
        }
    }

    // Just over a point of movement at idle in the 39 pt trace, with the same full-scale crest.
    static func listeningAmplitude(for level: Double) -> Double {
        let baseline = 0.06
        return baseline + (0.975 - baseline) * sqrt(level)
    }

    // Interpolate normalized levels, oldest first. Keep the leading edge moving
    // between readings without applying a second noise floor.
    static func energy(_ levels: [Float], age: Double, fraction: Double) -> Double {
        guard !levels.isEmpty else { return 0 }
        let last = levels.count - 1
        let position = min(Double(last), max(0, Double(last) - age - 1 + fraction))
        let lower = Int(position)
        let a = Double(levels[lower])
        let b = Double(levels[min(lower + 1, last)])
        return a + (b - a) * (position - Double(lower))
    }
}
