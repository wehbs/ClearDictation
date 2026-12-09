import Foundation

/// Pure RGBA color tokens shared between the companion app (`ClearDictation`)
/// and the keyboard extension (`ClearDictationKeyboard`) without importing UI frameworks.
public enum ClearDictationPalette {
    public struct RGBA: Equatable, Sendable {
        public let r: Double
        public let g: Double
        public let b: Double
        public let a: Double

        public init(r: Double, g: Double, b: Double, a: Double = 1.0) {
            self.r = r
            self.g = g
            self.b = b
            self.a = a
        }

        public init(hex: UInt32, a: Double = 1.0) {
            self.r = Double((hex >> 16) & 0xFF) / 255.0
            self.g = Double((hex >> 8) & 0xFF) / 255.0
            self.b = Double(hex & 0xFF) / 255.0
            self.a = a
        }
    }

    // Cool-neutral dark surfaces
    public static let bgDeep = RGBA(hex: 0x0A0B0D)
    public static let bgBase = RGBA(hex: 0x111316)
    public static let layer01 = RGBA(hex: 0x17191D)
    public static let layer02 = RGBA(hex: 0x202329)

    // Dark ink / monochrome accents
    public static let textBaseDark = RGBA(r: 1, g: 1, b: 1, a: 0.94)
    public static let textMutedDark = RGBA(r: 1, g: 1, b: 1, a: 0.56)
    public static let textFaintDark = RGBA(r: 1, g: 1, b: 1, a: 0.36)
    public static let bgContrastDark = RGBA(r: 1, g: 1, b: 1, a: 0.96)
    public static let textContrastDark = bgDeep

    // Light keyboard ink
    public static let textBaseLight = RGBA(hex: 0x14161B)
    public static let textMutedLight = RGBA(hex: 0x4E5461)

    // Borders
    public static let borderWeakDark = RGBA(r: 1, g: 1, b: 1, a: 0.06)
    public static let borderStrongDark = RGBA(r: 1, g: 1, b: 1, a: 0.11)

    // Semantic accents
    public static let danger = RGBA(hex: 0xE54D42)
    public static let dangerSurface = RGBA(hex: 0xE54D42, a: 0.14)
    public static let warning = RGBA(hex: 0xFF9500)
    public static let success = RGBA(hex: 0x34C759)

    // Waveform dot tints (cool-neutral to match the monochrome palette)
    public static let waveformDotDark = RGBA(hex: 0xEBEFF5)
    public static let waveformDotLight = RGBA(hex: 0x4E5461)
}
