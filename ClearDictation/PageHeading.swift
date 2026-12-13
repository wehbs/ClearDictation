import SwiftUI

/// Page titles share a small, still version of the stroke in the home waveform.
struct PageHeading: View {
    enum Navigation {
        case back
        case close(() -> Void)
        case none
    }

    let title: String
    var navigation: Navigation = .back
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        HStack(spacing: 4) {
            switch navigation {
            case .back:
                navigationButton("Back", symbol: "arrow.backward") { dismiss() }
            case .close(let close):
                navigationButton("Close", symbol: "xmark", action: close)
            case .none:
                EmptyView()
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) {
                    heading.fixedSize()
                    if !isSheet {
                        HeadingWave()
                            .frame(minWidth: 64, maxWidth: .infinity)
                            .frame(height: 34)
                    }
                }
                heading.fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.top, 16)
        .padding(.bottom, 8)
        .frame(maxWidth: AppTheme.maxColumnWidth)
        .padding(.horizontal, AppTheme.pageMargin)
        .frame(maxWidth: .infinity)
    }

    private var isSheet: Bool {
        if case .close = navigation { return true }
        return false
    }

    private var heading: some View {
        Text(title)
            .font(.system(isSheet ? .title : .largeTitle, design: .serif, weight: .semibold))
            .tracking(-1)
            .foregroundStyle(AppTheme.textBase)
            .accessibilityAddTraits(.isHeader)
    }

    private func navigationButton(_ label: LocalizedStringKey, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.title3.weight(.medium))
                .foregroundStyle(AppTheme.accent)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(PlainActionButtonStyle())
        .accessibilityLabel(label)
        .padding(.leading, -10)
    }
}

/// The lines start on the title baseline and cross just past the midpoint.
private struct HeadingWave: View {
    var body: some View {
        Canvas { context, size in
            let w = size.width
            let h = size.height
            let color = GraphicsContext.Shading.linearGradient(
                Gradient(colors: [AppTheme.accent.opacity(0), AppTheme.accent,
                                  Color(red: 0.61, green: 0.39, blue: 1),
                                  Color(red: 1, green: 0.39, blue: 0.57),
                                  Color.orange.opacity(0)]),
                startPoint: .zero, endPoint: CGPoint(x: w, y: 0)
            )
            for index in 0...4 {
                let t = CGFloat(index) / 4
                var path = Path()
                path.move(to: CGPoint(x: 0, y: h * 0.72))
                path.addCurve(
                    to: CGPoint(x: w * 0.56, y: h * 0.54),
                    control1: CGPoint(x: w * 0.4, y: h * 0.72),
                    control2: CGPoint(x: w * 0.41, y: h * (1.24 - t * 1.65))
                )
                path.addCurve(
                    to: CGPoint(x: w, y: h * 0.62),
                    control1: CGPoint(x: w * 0.68, y: h * (t * 1.32 - 0.02)),
                    control2: CGPoint(x: w * 0.72, y: h * 0.62)
                )
                context.opacity = index == 0 ? 1 : 0.65
                context.stroke(path, with: color, lineWidth: index == 0 ? 1.5 : 0.9)
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}
