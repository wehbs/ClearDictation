import SwiftUI

/// Concrete Tactile Field Recorder palette tokens shared between the companion app
/// and keyboard extension so both render the exact same Braun / Teenage Engineering hardware feel.
public struct TactilePalette: Sendable {
    public let isLightChassis: Bool
    public let chassisTop: Color
    public let chassisBottom: Color
    public let cardTop: Color
    public let cardBottom: Color
    public let cardBorder: Color
    public let topBevelHighlight: Color
    public let subtleRecess: Color

    public let inkPrimary: Color
    public let inkSecondary: Color
    public let inkTertiary: Color

    public let wellShadow: Color
    public let wellHighlight: Color

    public let accent: Color
    public let accentHighlight: Color
    public let accentDeep: Color
    public let accentForeground: Color
    public let ledGreen: Color
    public let ledAmber: Color
    public let ledRed: Color

    public let keyTop: Color
    public let keyBottom: Color
    public let keyLip: Color
    public let keyInk: Color

    public let darkKeyTop: Color
    public let darkKeyBottom: Color
    public let darkKeyLip: Color
    public let darkKeyInk: Color

    public let grilleDot: Color
    public let oledBackground: Color
    public let oledBorder: Color

    public var chassisGradient: LinearGradient {
        LinearGradient(colors: [chassisTop, chassisBottom], startPoint: .top, endPoint: .bottom)
    }

    public var cardGradient: LinearGradient {
        LinearGradient(colors: [cardTop, cardBottom], startPoint: .top, endPoint: .bottom)
    }

    public var accentGradient: LinearGradient {
        LinearGradient(colors: [accentHighlight, accent, accentDeep], startPoint: .top, endPoint: .bottom)
    }

    public var keyGradient: LinearGradient {
        LinearGradient(colors: [keyTop, keyBottom], startPoint: .top, endPoint: .bottom)
    }

    public var darkKeyGradient: LinearGradient {
        LinearGradient(colors: [darkKeyTop, darkKeyBottom], startPoint: .top, endPoint: .bottom)
    }

    public var preferredColorScheme: ColorScheme {
        isLightChassis ? .light : .dark
    }

    public static func resolve(_ colorway: HardwareColorway, systemScheme: ColorScheme) -> TactilePalette {
        switch colorway {
        case .auto:
            return systemScheme == .dark ? .matteGraphite : .studioCream
        case .studioCream:
            return .studioCream
        case .matteGraphite:
            return .matteGraphite
        case .fieldCobalt:
            return .fieldCobalt
        }
    }

    public static func swatchColor(for colorway: HardwareColorway, systemScheme: ColorScheme) -> Color {
        switch colorway {
        case .auto:
            return systemScheme == .dark ? matteGraphite.chassisTop : studioCream.chassisTop
        case .studioCream:
            return studioCream.chassisTop
        case .matteGraphite:
            return matteGraphite.chassisTop
        case .fieldCobalt:
            return fieldCobalt.chassisTop
        }
    }

    // MARK: - Studio Cream (Warm Braun / TE Matte Bone + Vermilion)

    public static let studioCream = TactilePalette(
        isLightChassis: true,
        chassisTop: Color(red: 0.949, green: 0.933, blue: 0.902),
        chassisBottom: Color(red: 0.878, green: 0.855, blue: 0.808),
        cardTop: Color(red: 0.976, green: 0.965, blue: 0.945),
        cardBottom: Color(red: 0.918, green: 0.898, blue: 0.859),
        cardBorder: Color(red: 0.11, green: 0.10, blue: 0.08).opacity(0.11),
        topBevelHighlight: Color.white.opacity(0.88),
        subtleRecess: Color(red: 0.84, green: 0.815, blue: 0.77).opacity(0.55),
        inkPrimary: Color(red: 0.118, green: 0.110, blue: 0.098),
        inkSecondary: Color(red: 0.420, green: 0.400, blue: 0.365),
        inkTertiary: Color(red: 0.560, green: 0.537, blue: 0.494),
        wellShadow: Color(red: 0.765, green: 0.737, blue: 0.686),
        wellHighlight: Color(red: 0.985, green: 0.973, blue: 0.953),
        accent: Color(red: 0.941, green: 0.306, blue: 0.137),
        accentHighlight: Color(red: 1.00, green: 0.443, blue: 0.290),
        accentDeep: Color(red: 0.745, green: 0.204, blue: 0.067),
        accentForeground: .white,
        ledGreen: Color(red: 0.239, green: 0.863, blue: 0.518),
        ledAmber: Color(red: 1.00, green: 0.690, blue: 0.125),
        ledRed: Color(red: 1.00, green: 0.231, blue: 0.188),
        keyTop: Color(red: 0.984, green: 0.976, blue: 0.957),
        keyBottom: Color(red: 0.875, green: 0.851, blue: 0.804),
        keyLip: Color(red: 0.741, green: 0.710, blue: 0.655),
        keyInk: Color(red: 0.149, green: 0.141, blue: 0.125),
        darkKeyTop: Color(red: 0.220, green: 0.227, blue: 0.247),
        darkKeyBottom: Color(red: 0.133, green: 0.141, blue: 0.157),
        darkKeyLip: Color(red: 0.071, green: 0.075, blue: 0.086),
        darkKeyInk: Color(red: 0.957, green: 0.945, blue: 0.918),
        grilleDot: Color(red: 0.118, green: 0.110, blue: 0.098).opacity(0.32),
        oledBackground: Color(red: 0.082, green: 0.090, blue: 0.102),
        oledBorder: Color.white.opacity(0.08)
    )

    // MARK: - Matte Graphite (Anodized Dark Slate + Electric Vermilion)

    public static let matteGraphite = TactilePalette(
        isLightChassis: false,
        chassisTop: Color(red: 0.173, green: 0.184, blue: 0.208),
        chassisBottom: Color(red: 0.114, green: 0.122, blue: 0.141),
        cardTop: Color(red: 0.204, green: 0.220, blue: 0.247),
        cardBottom: Color(red: 0.145, green: 0.157, blue: 0.180),
        cardBorder: Color.white.opacity(0.10),
        topBevelHighlight: Color.white.opacity(0.16),
        subtleRecess: Color.black.opacity(0.32),
        inkPrimary: Color(red: 0.949, green: 0.957, blue: 0.969),
        inkSecondary: Color(red: 0.608, green: 0.639, blue: 0.690),
        inkTertiary: Color(red: 0.455, green: 0.486, blue: 0.537),
        wellShadow: Color(red: 0.078, green: 0.086, blue: 0.102),
        wellHighlight: Color(red: 0.235, green: 0.251, blue: 0.282),
        accent: Color(red: 1.00, green: 0.361, blue: 0.169),
        accentHighlight: Color(red: 1.00, green: 0.510, blue: 0.349),
        accentDeep: Color(red: 0.788, green: 0.220, blue: 0.059),
        accentForeground: .white,
        ledGreen: Color(red: 0.239, green: 0.863, blue: 0.518),
        ledAmber: Color(red: 1.00, green: 0.710, blue: 0.180),
        ledRed: Color(red: 1.00, green: 0.255, blue: 0.212),
        keyTop: Color(red: 0.243, green: 0.259, blue: 0.290),
        keyBottom: Color(red: 0.169, green: 0.180, blue: 0.204),
        keyLip: Color(red: 0.086, green: 0.094, blue: 0.110),
        keyInk: Color(red: 0.937, green: 0.949, blue: 0.965),
        darkKeyTop: Color(red: 0.137, green: 0.149, blue: 0.173),
        darkKeyBottom: Color(red: 0.086, green: 0.094, blue: 0.110),
        darkKeyLip: Color(red: 0.043, green: 0.047, blue: 0.055),
        darkKeyInk: Color(red: 0.835, green: 0.859, blue: 0.894),
        grilleDot: Color.black.opacity(0.55),
        oledBackground: Color(red: 0.059, green: 0.067, blue: 0.078),
        oledBorder: Color.white.opacity(0.09)
    )

    // MARK: - Field Cobalt (Industrial Cobalt + Dieter Studio Amber)

    public static let fieldCobalt = TactilePalette(
        isLightChassis: false,
        chassisTop: Color(red: 0.161, green: 0.275, blue: 0.514),
        chassisBottom: Color(red: 0.102, green: 0.188, blue: 0.376),
        cardTop: Color(red: 0.192, green: 0.318, blue: 0.576),
        cardBottom: Color(red: 0.129, green: 0.227, blue: 0.439),
        cardBorder: Color.white.opacity(0.15),
        topBevelHighlight: Color.white.opacity(0.24),
        subtleRecess: Color(red: 0.055, green: 0.110, blue: 0.240).opacity(0.50),
        inkPrimary: Color(red: 0.957, green: 0.969, blue: 1.00),
        inkSecondary: Color(red: 0.706, green: 0.784, blue: 0.929),
        inkTertiary: Color(red: 0.545, green: 0.647, blue: 0.839),
        wellShadow: Color(red: 0.071, green: 0.137, blue: 0.286),
        wellHighlight: Color(red: 0.235, green: 0.373, blue: 0.659),
        accent: Color(red: 1.00, green: 0.745, blue: 0.180),
        accentHighlight: Color(red: 1.00, green: 0.835, blue: 0.420),
        accentDeep: Color(red: 0.800, green: 0.545, blue: 0.031),
        accentForeground: Color(red: 0.086, green: 0.114, blue: 0.180),
        ledGreen: Color(red: 0.275, green: 0.902, blue: 0.588),
        ledAmber: Color(red: 1.00, green: 0.745, blue: 0.180),
        ledRed: Color(red: 1.00, green: 0.310, blue: 0.275),
        keyTop: Color(red: 0.224, green: 0.357, blue: 0.631),
        keyBottom: Color(red: 0.153, green: 0.263, blue: 0.490),
        keyLip: Color(red: 0.086, green: 0.157, blue: 0.314),
        keyInk: Color(red: 0.961, green: 0.973, blue: 1.00),
        darkKeyTop: Color(red: 0.106, green: 0.184, blue: 0.361),
        darkKeyBottom: Color(red: 0.071, green: 0.129, blue: 0.259),
        darkKeyLip: Color(red: 0.039, green: 0.078, blue: 0.169),
        darkKeyInk: Color(red: 0.863, green: 0.906, blue: 1.00),
        grilleDot: Color(red: 0.031, green: 0.071, blue: 0.165).opacity(0.55),
        oledBackground: Color(red: 0.051, green: 0.086, blue: 0.161),
        oledBorder: Color.white.opacity(0.11)
    )
}
