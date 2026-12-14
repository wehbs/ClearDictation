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

        fileprivate init(gray: UInt8, a: Double = 1) {
            let value = Double(gray) / 255
            self.init(r: value, g: value, b: value, a: a)
        }
    }

    // Surfaces
    public static let bgDeep = RGBA(gray: 0x00)
    public static let bgBase = RGBA(gray: 0x17)
    public static let layer01 = RGBA(gray: 0x23)
    public static let layer02 = RGBA(gray: 0x30)

    public static let bgDeepDarkElevated = RGBA(gray: 0x0F)
    public static let bgBaseDarkElevated = layer01
    public static let layer01DarkElevated = RGBA(gray: 0x2B)
    public static let layer02DarkElevated = RGBA(gray: 0x36)

    public static let bgDeepLight = RGBA(gray: 0xF4)
    public static let bgBaseLight = RGBA(gray: 0xFF)
    public static let layer01Light = RGBA(gray: 0xEB)
    public static let layer02Light = RGBA(gray: 0xE1)

    public static let accentDark = RGBA(gray: 0xFF)
    public static let accentLight = RGBA(gray: 0x0D)

    // Text and inverse controls
    public static let textBaseDark = RGBA(gray: 0xFF, a: 0.95)
    public static let textMutedDark = RGBA(gray: 0xFF, a: 0.71)
    public static let textFaintDark = RGBA(gray: 0xFF, a: 0.60)
    public static let textMutedDarkHighContrast = RGBA(gray: 0xFF, a: 0.80)
    public static let textFaintDarkHighContrast = RGBA(gray: 0xFF, a: 0.68)
    public static let bgContrastDark = accentDark
    public static let textContrastDark = bgDeep

    public static let textBaseLight = RGBA(gray: 0x16)
    public static let textMutedLight = RGBA(gray: 0x51)
    public static let textFaintLight = RGBA(gray: 0x5F)
    public static let textMutedLightHighContrast = RGBA(gray: 0x33)
    public static let textFaintLightHighContrast = RGBA(gray: 0x42)
    public static let bgContrastLight = accentLight
    public static let textContrastLight = bgBaseLight

    // Borders
    public static let borderWeakDark = RGBA(gray: 0xFF, a: 0.09)
    public static let borderStrongDark = RGBA(gray: 0xFF, a: 0.18)
    public static let borderHighContrastDark = RGBA(gray: 0xFF, a: 0.34)
    public static let borderWeakLight = RGBA(gray: 0x16, a: 0.09)
    public static let borderStrongLight = RGBA(gray: 0x16, a: 0.18)
    public static let borderHighContrastLight = RGBA(gray: 0x16, a: 0.36)

    // Status is also conveyed through text and symbols.
    public static let danger = RGBA(gray: 0xDC)
    public static let dangerSurface = RGBA(gray: 0xFF, a: 0.09)
    public static let warning = RGBA(gray: 0xD2)
    public static let success = RGBA(gray: 0xAD)

    public static let dangerLight = RGBA(gray: 0x2C)
    public static let dangerSurfaceLight = RGBA(gray: 0x00, a: 0.08)
    public static let warningLight = RGBA(gray: 0x40)
    public static let successLight = RGBA(gray: 0x4F)
}
