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
| High | Home | A test box, an expand icon and a second scratchpad repeated the same job. | Home, Keyboard Setup and empty History with saving enabled use “Open Scratchpad”. Done keeps the draft in memory and changes the action to “Continue Writing”. |
| High | Navigation | The custom page title could overlap Back on a standard iPhone. | Match Scratchpad’s compact inline title on every submenu. Let SwiftUI place Back and Add. Keep the wordmark on the home screen and the animated waveform on Home and the keyboard. |
| High | Bulk deletion | The trash icon beside History search affected every saved dictation, even when only one result was visible. | Keep “Delete All History…” in the History menu. Hide the menu when the list is empty or filtered and confirm the count. Delete terms and snippets individually, with Undo. |
| Medium | Feedback | Confirmation messages repeated visible edits and could replace Undo. | Let edits speak for themselves and keep VoiceOver announcements. Scratchpad briefly shows a green check on Copy. Reserve messages for Undo, context-menu copies, moves, import results and errors. Give Undo priority. |
| Medium | Setup | Completed steps kept showing instructions, status labels and actions. | Collapse completed steps to checkmarks. Keep the microphone explanation, Full Access instructions and a way to try the keyboard. |
| Medium | Settings | Every model and style had a description, status or recommendation. | Show current choices in menus. Keep storage, privacy, fallback and availability information close to the affected choice. |
| Medium | Dictionary | The picker hid other dictionaries and their sizes. The empty state repeated the add action in helper text. | Keep dictionary pills, term counts and “+ New” together. Show linked styles beside “Edit Dictionary”. Use the same placement for Add, Import and Share as Snippets. |
| Medium | Snippets | Add crowded the search field. Import and Share took up space even when browsing. | Keep Add one tap away. Put Import and Share in the native ••• menu. Hide Share when the list is empty or filtered. Keep Say and Insert in the editor. |
| Medium | History | Model identifiers and timings competed with the dictated words. “Recordings” suggested stored audio. | Show text and date. Keep the original transcript and timing details available on demand. |
| Medium | Globe | The custom symbol measured 16 points across on the closed Duo. Apple's measured 20. | Draw the globe at 20 points. Keep the button frame, center, long press and utility row unchanged. |

## Visual checks

At the default text size, all four links fit on the iPhone Duo and iPhone 17 Pro after setup. The Duo’s outer display puts submenu titles at the top left and Back and Add in the right rail. The 17 Pro centers the title between the controls. Even Third-Party Licenses fits on one line on both phones. On the 17 Pro, the Settings title stays the same size as you scroll. Back from Third-Party Licenses restored the scroll position in Settings. A left-edge swipe returned home on both simulators.

<img src="Scratchpad.png" width="35%" alt="Scratchpad with the keyboard open on iPhone Duo"> <img src="DuoSettings.png" width="35%" alt="Save Dictation History between Record When Keyboard Opens and Haptics on iPhone Duo"> <img src="HistoryOff.png" width="23%" alt="Empty History with a shortcut to Settings when saving is off">

<img src="Snippets.png" width="26%" alt="Snippets on iPhone 17 Pro with the Import and Share menu open"> <img src="DuoDictionary.png" width="39%" alt="Dictionary on iPhone Duo with Add and More below Back in the right rail"> <img src="HistoryMenu.png" width="26%" alt="The History menu on iPhone 17 Pro with Delete All History">

Dictionary, Snippets and History use the same row height. Each row shows one line for the term, trigger or dictation and one for the rule, replacement or date. A term without a rule sits in the middle of its row. Long lines end in an ellipsis. Line breaks become spaces in the preview only. On both simulators, short, long and multiline entries occupied 74 points at the default text size. Search still matched a word beyond the ellipsis, and opening a snippet or dictation showed its original line breaks.

The screenshots use sample data. On both phones, filtering the list left Import in the ••• menu and hid Share. Add still opened the editor. We opened the file picker and verified that Share offered the selected dictionary on the Duo and the snippets collection on the 17 Pro. We canceled each sheet without transferring any data. The term editor keeps Delete above Save on the Duo. Adding a term from History opens a full-height sheet so you can see the destination.

Save Dictation History is under Settings → Keyboard. Turning it off leaves existing entries in place. On both simulators, Open Settings from an empty, disabled History went straight to the switch. After enabling it, Back returned to History with Open Scratchpad available. Filtering the list hid the History menu. We confirmed the deletion count and tested deletion with isolated sample entries.

Opening Scratchpad from Keyboard Setup now waits for the sheet to close. On both simulators, Done stayed above the keyboard and returned home. We also checked search, clearing a query and closing a form with unsaved changes.

We checked Home at all 12 Dynamic Type sizes on the iPhone Duo and 17 Pro simulators. At the largest size, the General dictionary name now fits in full and the Scratchpad controls stay on one line. The Undo message has its own space above the controls. We verified that Undo restored the draft and Done worked while Undo was visible. If you leave immediately, Undo remains available on Home until the timer expires.

<img src="DuoDraftAX.png" width="39%" alt="Clear, Copy and Done at the largest text size on iPhone Duo"> <img src="DuoClearAX.png" width="39%" alt="Undo above the Done button after clearing the same draft">

To check the waveform after a background transition, open Scratchpad with the keyboard visible. Go to the Home Screen, return to Scratchpad and start hands-free dictation. Pause for two seconds, speak, then cancel. Repeat several times without terminating the app. The trace should stay visible through silence, respond to speech and return to the idle wave. On the Duo simulator, a SwiftUI Canvas could go blank after several returns while its drawing code kept running. The waveform now uses gradient strokes on SwiftUI paths.

The companion uses a black background, charcoal surfaces and white primary controls. Switches use iOS green when on and gray when off. Destructive actions use system red. We checked the white trash symbol on a red background in Dictionary, Snippets and History. We also deleted and restored a sample term, snippet and Scratchpad draft.

<img src="HistorySwipe.png" width="26%" alt="Swipe to reveal the red Delete action in History on iPhone 17 Pro"> <img src="DuoDelete.png" width="39%" alt="Red Delete Dictionary action above Save on iPhone Duo">

The waveform uses a white line on black or a black line on white. The surrounding strands vary in brightness to stay distinct at crossings. The keyboard shows a red microphone or lock while recording and a green checkmark after insertion. Warnings use system orange. Symbols and text keep each state recognizable without color.

The globe measured 60 × 60 pixels on both keyboards at 3× in closed portrait and open landscape on the Duo simulator. Layout tests cover the centers in all four Duo poses. The other two poses still need a visual comparison. Check live microphone response on hardware.

The priority ratings are design judgments. The review used Apple's Human Interface Guidelines on [visual hierarchy](https://developer.apple.com/design/human-interface-guidelines/layout#Visual-hierarchy) (“Order content by relative importance”), [motion](https://developer.apple.com/design/human-interface-guidelines/motion#Best-practices) (“Make motion optional”) and [custom keyboards](https://developer.apple.com/design/human-interface-guidelines/virtual-keyboards#Custom-keyboards) (“Provide an obvious and easy way to switch between keyboards”).
