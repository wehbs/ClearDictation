# Clear Dictation UI review

The old home screen gave the test field, preferences, system settings and saved text roughly equal weight. The proposal gives the first screen one job. Open the keyboard, try a draft and return to it later in the same session.

![Keyboard moving from idle through recording, processing and insertion](VoiceTrace.gif)

The clip shows the SwiftUI keyboard running in the simulator with synthetic audio levels. The app uses the existing microphone peaks. No demo audio or simulated capture path ships in either target.

<img src="Home.png" width="31%" alt="Scratchpad home"> <img src="Scratchpad.png" width="31%" alt="Draft with the keyboard open"> <img src="Settings.png" width="31%" alt="Speech, cleanup and writing preferences">

## Findings and changes

| Priority | Surface | What got in the way | Proposed change |
| --- | --- | --- | --- |
| High | Keyboard | A separate waveform button and a recessed dotted strip both started dictation. The animation kept moving through quiet speech. | One 44-point key accepts a tap or hold. Speech fans the strands apart and sends peaks out from the center. The strands converge during pauses. A smaller traveling pulse marks processing. |
| High | Home | A test box, an expand icon and a second scratchpad repeated the same job. | Use one editor. Done keeps the draft in memory. Continue Writing returns to it. Held text and download failures still surface on home. |
| High | Navigation | Switching between saved words, snippets and history required returning home. | Give each a native tab. Use the gear for Settings and keep iOS Settings beside keyboard setup. |
| Medium | Setup | Completed steps kept showing instructions, status labels and actions. | Collapse completed steps to checkmarks. Keep the microphone explanation, Full Access instructions and a way to try the keyboard. |
| Medium | Settings | Every model and style had a description, status or recommendation. | Show current choices in menus. Keep storage, privacy, fallback and availability information close to the affected choice. |
| Medium | Dictionary and snippets | Empty lists repeated toolbar actions. Bulk deletion sat beside everyday edits. | Offer one add action. Keep transfer and bulk actions in the menu. Use Say and Insert in snippet editing. |
| Medium | History | Model identifiers and timings competed with the dictated words. “Recordings” suggested stored audio. | Show text and date. Keep the original transcript and timing details available on demand. |
| Medium | Globe | The custom symbol measured 16 points across on the closed Duo. Apple's measured 20. | Draw the globe at 20 points. Keep the button frame, center, long press and utility row unchanged. |

## Visual checks

Violet and coral strands cross a bright central line on a near-black indigo background. The keyboard follows its host and uses deeper colors on light backgrounds. The calculated contrast of the label on the lavender primary action is 14.6 to 1. Secondary text at 60% white over the base surface is approximately 7.0 to 1.

The globe measured 60 × 60 pixels on both keyboards at 3× in closed portrait and open landscape on the Duo simulator. Layout tests cover the centers in all four Duo poses. The other two poses still need a visual comparison. Check live microphone response on hardware and the full Dynamic Type range after choosing the design.

The priority ratings are design judgments. The review used Apple's Human Interface Guidelines on [visual hierarchy](https://developer.apple.com/design/human-interface-guidelines/layout#Visual-hierarchy) (“Order content by relative importance”), [motion](https://developer.apple.com/design/human-interface-guidelines/motion#Best-practices) (“Make motion optional”) and [custom keyboards](https://developer.apple.com/design/human-interface-guidelines/virtual-keyboards#Custom-keyboards) (“Provide an obvious and easy way to switch between keyboards”).
