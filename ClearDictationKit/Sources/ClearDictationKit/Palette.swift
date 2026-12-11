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

    // Cool-neutral dark surfaces (base)
    public static let bgDeep = RGBA(hex: 0x0A0B0D)
    public static let bgBase = RGBA(hex: 0x14171B)
    public static let layer01 = RGBA(hex: 0x1B1F25)
    public static let layer02 = RGBA(hex: 0x242931)

    // Cool-neutral dark surfaces (elevated modal sheets)
    public static let bgDeepDarkElevated = RGBA(hex: 0x121418)
    public static let bgBaseDarkElevated = RGBA(hex: 0x1B1F25)
    public static let layer01DarkElevated = RGBA(hex: 0x232830)
    public static let layer02DarkElevated = RGBA(hex: 0x2C323C)

    // Cool-neutral light surfaces
    public static let bgDeepLight = RGBA(hex: 0xF2F4F7)
    public static let bgBaseLight = RGBA(hex: 0xFFFFFF)
    public static let layer01Light = RGBA(hex: 0xE9EDF2)
    public static let layer02Light = RGBA(hex: 0xDFE4EB)

    // Dark ink / monochrome accents (WCAG AA/AAA verified on bgDeep..layer02)
    public static let textBaseDark = RGBA(r: 1, g: 1, b: 1, a: 0.95)
    public static let textMutedDark = RGBA(r: 1, g: 1, b: 1, a: 0.64)
    public static let textFaintDark = RGBA(r: 1, g: 1, b: 1, a: 0.52)
    public static let textMutedDarkHighContrast = RGBA(r: 1, g: 1, b: 1, a: 0.80)
    public static let textFaintDarkHighContrast = RGBA(r: 1, g: 1, b: 1, a: 0.68)
    public static let bgContrastDark = RGBA(r: 1, g: 1, b: 1, a: 0.96)
    public static let textContrastDark = bgDeep

    // Light ink / monochrome accents (WCAG AA/AAA verified on bgDeepLight..layer02Light)
    public static let textBaseLight = RGBA(hex: 0x14161B)
    public static let textMutedLight = RGBA(hex: 0x4B5260)
    public static let textFaintLight = RGBA(hex: 0x586070)
    public static let textMutedLightHighContrast = RGBA(hex: 0x2E333D)
    public static let textFaintLightHighContrast = RGBA(hex: 0x3D4350)
    public static let bgContrastLight = RGBA(hex: 0x14161B)
    public static let textContrastLight = RGBA(hex: 0xFFFFFF)

    // Borders
    public static let borderWeakDark = RGBA(r: 1, g: 1, b: 1, a: 0.09)
    public static let borderStrongDark = RGBA(r: 1, g: 1, b: 1, a: 0.18)
    public static let borderHighContrastDark = RGBA(r: 1, g: 1, b: 1, a: 0.34)
    public static let borderWeakLight = RGBA(hex: 0x14161B, a: 0.09)
    public static let borderStrongLight = RGBA(hex: 0x14161B, a: 0.18)
    public static let borderHighContrastLight = RGBA(hex: 0x14161B, a: 0.36)

    // Semantic accents (Dark: >= 4.8:1 on layer02 & dangerSurface; Light: >= 4.65:1 even on #D5D7DD chrome)
    public static let danger = RGBA(hex: 0xFF5C52)
    public static let dangerSurface = RGBA(hex: 0xFF5C52, a: 0.14)
    public static let warning = RGBA(hex: 0xFF9F0A)
    public static let success = RGBA(hex: 0x30D158)

    public static let dangerLight = RGBA(hex: 0xB32018)
    public static let dangerSurfaceLight = RGBA(hex: 0xB32018, a: 0.10)
    public static let warningLight = RGBA(hex: 0x994F00)
    public static let successLight = RGBA(hex: 0x106C2B)

    // Waveform dot tints (cool-neutral to match the monochrome palette)
    public static let waveformDotDark = RGBA(hex: 0xEBEFF5)
    public static let waveformDotLight = RGBA(hex: 0x4B5260)
}
