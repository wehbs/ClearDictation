import CoreGraphics

/// Pure layout metrics for the keyboard's bottom utility row and outer margins.
///
/// Aligns ClearDictation's `InputModeSwitchKey` (Globe) to Apple's system keyboard Globe key
/// across all four iPhone Duo poses (Closed Portrait, Closed Landscape, Open Portrait,
/// Open Landscape) while keeping regular Face ID slab iPhones (`needsInputModeSwitchKey == false`)
/// on the original compact layout.
struct KeyboardUtilityLayout: Equatable, Sendable {
    enum Pose: Equatable, Sendable {
        case standardNoGlobe
        case compactPortrait
        case duoClosedPortrait
        case duoClosedLandscape
        case duoOpenPortrait
        case duoOpenLandscape
    }

    let pose: Pose
    let showsBottomUndoAndGlobe: Bool
    let outerHorizontalInset: CGFloat
    let stageHorizontalInset: CGFloat
    let keySpacing: CGFloat
    let keyHeight: CGFloat
    let bottomPadding: CGFloat
    let undoWidth: CGFloat
    let globeWidth: CGFloat
    let returnWidth: CGFloat
    let backspaceWidth: CGFloat
    let glyphPointSize: CGFloat
    let cornerRadius: CGFloat

    // Size the symbol independently of the key frame and the other editing keys.
    var globePointSize: CGFloat { 20 }

    /// Center X of the Globe keycap in `UIInputViewController.view`-local coordinates,
    /// or `nil` when the system provides its own Globe bar (`needsInputModeSwitchKey == false`).
    var globeCenterX: CGFloat? {
        guard showsBottomUndoAndGlobe else { return nil }
        return outerHorizontalInset + undoWidth + keySpacing + (globeWidth / 2)
    }

    /// Distance from the bottom edge of `UIInputViewController.view` to the vertical center
    /// of the bottom utility key row.
    var keyRowCenterFromBottom: CGFloat {
        bottomPadding + (keyHeight / 2)
    }

    static func resolve(
        containerWidth: CGFloat,
        needsInputModeSwitchKey: Bool,
        isLandscape: Bool
    ) -> KeyboardUtilityLayout {
        guard needsInputModeSwitchKey else {
            return KeyboardUtilityLayout(
                pose: .standardNoGlobe,
                showsBottomUndoAndGlobe: false,
                outerHorizontalInset: 12,
                stageHorizontalInset: 12,
                keySpacing: 6,
                keyHeight: 42,
                bottomPadding: 8,
                undoWidth: 0,
                globeWidth: 0,
                returnWidth: 56,
                backspaceWidth: 44,
                glyphPointSize: 15,
                cornerRadius: 8.5
            )
        }

        if isLandscape {
            if containerWidth >= 680 {
                // iPhone Duo Open Landscape (951x669 screen, view width ~801 pt at x=75, y=499..653)
                // Apple Globe: screen x=159..222 (w=64, cx=191.0 -> local cx=116.0),
                //              screen y=610..648 (h=39, cy=629.5 -> 23.5 pt above view.maxY=653)
                return KeyboardUtilityLayout(
                    pose: .duoOpenLandscape,
                    showsBottomUndoAndGlobe: true,
                    outerHorizontalInset: 10,
                    stageHorizontalInset: 10,
                    keySpacing: 10,
                    keyHeight: 39,
                    bottomPadding: 4,
                    undoWidth: 64,
                    globeWidth: 64,
                    returnWidth: 80,
                    backspaceWidth: 64,
                    glyphPointSize: 18,
                    cornerRadius: 8.5
                )
            }

            // iPhone Duo Closed Landscape (678x466 screen, view width ~528 pt at x=75, y=296..450)
            // Apple Globe: screen x=132..177 (w=46, cx=155.0 -> local cx=80.0),
            //              screen y=412..445 (h=34, cy=429.0 -> 21.0 pt above view.maxY=450)
            return KeyboardUtilityLayout(
                pose: .duoClosedLandscape,
                showsBottomUndoAndGlobe: true,
                outerHorizontalInset: 5,
                stageHorizontalInset: 8,
                keySpacing: 6,
                keyHeight: 36,
                bottomPadding: 3,
                undoWidth: 46,
                globeWidth: 46,
                returnWidth: 64,
                backspaceWidth: 48,
                glyphPointSize: 16,
                cornerRadius: 8
            )
        }

        if containerWidth >= 560 {
            // iPhone Duo Open Portrait (669x951 screen, view width ~655 pt at x=7, y=727..881)
            // Apple Globe: screen x=78..128 (w=51, cx=103.5 -> local cx=96.5),
            //              screen y=832..877 (h=46, cy=855.0 -> 26.0 pt above view.maxY=881)
            return KeyboardUtilityLayout(
                pose: .duoOpenPortrait,
                showsBottomUndoAndGlobe: true,
                outerHorizontalInset: 11,
                stageHorizontalInset: 11,
                keySpacing: 9,
                keyHeight: 46,
                bottomPadding: 3,
                undoWidth: 51,
                globeWidth: 51,
                returnWidth: 72,
                backspaceWidth: 52,
                glyphPointSize: 17,
                cornerRadius: 9
            )
        }

        if containerWidth >= 420 {
            // iPhone Duo Closed Portrait (466x678 screen, view width ~452 pt at x=7, y=491..645)
            // Apple Globe: screen x=52..92 (w=41, cx=72.5 -> local cx=65.5),
            //              screen y=594..638 (h=45, cy=616.5 -> 28.5 pt above view.maxY=645)
            return KeyboardUtilityLayout(
                pose: .duoClosedPortrait,
                showsBottomUndoAndGlobe: true,
                outerHorizontalInset: 1,
                stageHorizontalInset: 8,
                keySpacing: 5,
                keyHeight: 45,
                bottomPadding: 7,
                undoWidth: 39,
                globeWidth: 41,
                returnWidth: 56,
                backspaceWidth: 44,
                glyphPointSize: 16,
                cornerRadius: 8.5
            )
        }

        // Narrower portrait phones that require an in-keyboard Globe key (e.g., compact / SE-width).
        return KeyboardUtilityLayout(
            pose: .compactPortrait,
            showsBottomUndoAndGlobe: true,
            outerHorizontalInset: 4,
            stageHorizontalInset: 10,
            keySpacing: 5,
            keyHeight: 42,
            bottomPadding: 6,
            undoWidth: 38,
            globeWidth: 40,
            returnWidth: 52,
            backspaceWidth: 42,
            glyphPointSize: 16,
            cornerRadius: 8.5
        )
    }
}
