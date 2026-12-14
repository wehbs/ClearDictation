# Clear Dictation UI review

The companion opens to a single page. A serif wordmark sits above the waveform. Dictionary, Snippets, History and Settings open from the list below the writing controls.

![Keyboard moving from idle through recording, processing and insertion](VoiceTrace.gif)

The simulator clip starts with soft peaks, rises into louder syllables, then pauses before a second phrase. Both keyboards use the same synthetic input. The preview code lives outside the project.

The wave responds above 0.5% of full scale. Each 100 ms audio chunk supplies two independent 50 ms peak readings, so a quiet syllable can follow a loud one without inheriting its peak. This changes the visual response only. The recording level and the threshold for transcribing speech stay the same.

<img src="Home.png" width="34%" alt="Home on iPhone 17 Pro"> <img src="Settings.png" width="34%" alt="Speech, cleanup and writing preferences">

## App icon

<img src="../ClearDictation/Assets.xcassets/AppIcon.appiconset/AppIcon.png" width="112" alt="A white wave over two silver strands on black">

The icon uses the same three strands in every appearance. A wider white strand stays visible where the curves cross. iOS can apply the user's Home Screen tint.

Export [AppIcon.svg](AppIcon.svg) at 1024 × 1024 in grayscale with square corners and no alpha channel.

## Findings and changes

| Priority | Surface | What got in the way | Proposed change |
| --- | --- | --- | --- |
| High | Keyboard | A separate waveform button and a recessed dotted strip both started dictation. The animation kept moving through quiet speech. | One 44-point key accepts a tap or hold. Speech fans the strands apart and sends peaks out from the center. The strands converge during pauses. A smaller traveling pulse marks processing. |
| High | Home | A test box, an expand icon and a second scratchpad repeated the same job. | Home, Keyboard Setup and empty History use “Open Scratchpad”. Done keeps the draft in memory and changes the action to “Continue Writing”. |
| High | Navigation | The custom page title could overlap Back on a standard iPhone. | Match Scratchpad’s compact inline title on every submenu. Let SwiftUI place Back and Add. Keep the wordmark on the home screen and the animated waveform on Home and the keyboard. |
| High | Bulk deletion | The trash icon beside History search affected every saved dictation, even when only one result was visible. | Put “Delete All History…” and “Save on This iPhone” in the History menu. Hide deletion when the list is empty or filtered and confirm the count. Delete terms and snippets individually, with Undo. |
| Medium | Setup | Completed steps kept showing instructions, status labels and actions. | Collapse completed steps to checkmarks. Keep the microphone explanation, Full Access instructions and a way to try the keyboard. |
| Medium | Settings | Every model and style had a description, status or recommendation. | Show current choices in menus. Keep storage, privacy, fallback and availability information close to the affected choice. |
| Medium | Dictionary | The picker hid other dictionaries and their sizes. The empty state repeated the add action in helper text. | Keep dictionary pills, term counts and “+ New” together. Show linked styles beside “Edit Dictionary”. Use the same placement for Add, Import and Share as Snippets. |
| Medium | Snippets | Add crowded the search field. Import and Share separated search from its results. | Pin Import to the bottom. Once there are entries, show Share beside it and move Add into native navigation. Hide the footer during search. Keep Say and Insert in the editor. |
| Medium | History | Model identifiers and timings competed with the dictated words. “Recordings” suggested stored audio. | Show text and date. Keep the original transcript and timing details available on demand. |
| Medium | Globe | The custom symbol measured 16 points across on the closed Duo. Apple's measured 20. | Draw the globe at 20 points. Keep the button frame, center, long press and utility row unchanged. |

## Visual checks

At the default text size, all four links fit on the iPhone Duo and iPhone 17 Pro after setup. The Duo’s outer display puts submenu titles at the top left and Back and Add in the right rail. The 17 Pro centers the title between the controls. Even Third-Party Licenses fits on one line on both phones. On the 17 Pro, the Settings title stays the same size as you scroll. Back from Third-Party Licenses restored the scroll position in Settings. A left-edge swipe returned home on both simulators.

<img src="Scratchpad.png" width="42%" alt="Scratchpad with the keyboard open on iPhone Duo"> <img src="DuoSettings.png" width="42%" alt="Duo Settings with Haptics on in green and Record When Keyboard Opens off in gray">

<img src="Snippets.png" width="26%" alt="Snippets on iPhone 17 Pro with Import and Share pinned at the bottom"> <img src="DuoDictionary.png" width="39%" alt="Dictionary on iPhone Duo with a fixed footer and Add below Back in the right rail"> <img src="HistoryMenu.png" width="26%" alt="The History menu on iPhone 17 Pro with Save on This iPhone and Delete All History">

The screenshots use sample data. The footer stayed in place as we scrolled through 30 terms on the Duo. The last term was fully visible. On both phones, Undo appeared above the footer and focusing search hid the footer. We opened the file picker and share sheet without transferring any data. The term editor keeps Delete above Save on the Duo. Adding a term from History opens a full-height sheet so you can see the destination.

The History menu appears in the Duo’s right rail and at the top right on the 17 Pro. We checked the save toggle with an empty history, filtered three dictations down to one to verify that Delete All disappeared, and canceled the confirmation for the full list.

Opening Scratchpad from Keyboard Setup now waits for the sheet to close. On both simulators, Done stayed above the keyboard and returned home. We also checked search, clearing a query and closing a form with unsaved changes.

To check the waveform after a background transition, open Scratchpad with the keyboard visible. Go to the Home Screen, return to Scratchpad and start hands-free dictation. Pause for two seconds, speak, then cancel. Repeat several times without terminating the app. The trace should stay visible through silence, respond to speech and return to the idle wave. On the Duo simulator, a SwiftUI Canvas could go blank after several returns while its drawing code kept running. The waveform now uses gradient strokes on SwiftUI paths.

The companion uses a black background, charcoal surfaces and white primary controls. Switches use the native iOS colors, green when on and gray when off. On the keyboard, the waveform uses a white line on black or a black line on white. The surrounding strands vary in brightness to stay distinct at crossings. Symbols distinguish warnings and confirmations. Native iOS alerts retain the system's red destructive action.

The globe measured 60 × 60 pixels on both keyboards at 3× in closed portrait and open landscape on the Duo simulator. Layout tests cover the centers in all four Duo poses. The other two poses still need a visual comparison. Check live microphone response on hardware and the full Dynamic Type range after choosing the design.

The priority ratings are design judgments. The review used Apple's Human Interface Guidelines on [visual hierarchy](https://developer.apple.com/design/human-interface-guidelines/layout#Visual-hierarchy) (“Order content by relative importance”), [motion](https://developer.apple.com/design/human-interface-guidelines/motion#Best-practices) (“Make motion optional”) and [custom keyboards](https://developer.apple.com/design/human-interface-guidelines/virtual-keyboards#Custom-keyboards) (“Provide an obvious and easy way to switch between keyboards”).
