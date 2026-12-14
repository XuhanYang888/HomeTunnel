# HomeTunnel menu bar review

**Overall rating after revision — Good.** The menu lets a MacBook owner check and change the home route in one place. The day and night landscape makes the state recognizable, and the text and native switch remain usable without interpreting the illustration.

Reviewed SwiftUI and AppKit source, the supplied image, new renders, and the live menu on macOS 27.2.1. Guideline references below use the local Apple Design skill at revision `244c446`.

## Findings and changes

| Priority | Observation and change | Reference |
| --- | --- | --- |
| Critical, fixed | The public IP and footer text measured 3.07:1 against the original light preview. System label color at 78% opacity now gives 5.40:1 in light and 8.05:1 in dark. Increased Contrast uses full strength. The guideline for this size is 4.5:1. | `accessibility.md › Vision` — “Strive to meet color contrast minimum standards.” See `Panel.swift:20`. |
| High, fixed | The copy action was only as tall as its text. It now shares a 30 pt minimum height and hover feedback with Settings and Quit. The macOS guideline gives 28 × 28 pt as the default control size. | `accessibility.md › Mobility`, `Panel.swift:169–176` |
| High, fixed | The full-size popover ignored the system safe area and clipped all four edges. AppKit now positions the whole SwiftUI host inside its visible content rectangle. The 8 pt inset between the 20 pt frame and 12 pt artwork corners follows the requested design. | `App.swift` popover setup and `checkPanel()`, `Panel.swift` layout |
| Medium, fixed | A green online dot could appear while the route was off. Only the routing state gets a colored indicator now. Device availability and latency stay on the device row. | `toggles.md › Best practices` — “Make sure the visual differences in a toggle’s state are obvious.” |
| Low, fixed | Row icons and labels now share columns. One divider separates information from commands. Settings guidance uses leading alignment and changes after saving a network. | `layout.md › Visual hierarchy` — “Align elements to make them easier to scan”. See `Panel.swift` and `Settings.swift`. |

## Menu bar interaction

The house remains the connection indicator. The native selection highlight shows when the panel is open. HomeTunnel keeps the popover because it combines independent routing and Keep Awake switches with live status and a copy action. See `the-menu-bar.md › Menu bar extras` and `popovers.md › Best practices`.

One click used to reach both transient dismissal and the button action. The button now owns the toggle. Outside clicks, Escape and focus loss dismiss the popover. The icon and panel stay anchored while the entire panel fades. My timing choices are 150 ms to open, 110 ms to close and 140 ms for the icon highlight. A new click can reverse a fade. Reduce Motion skips these effects. See `motion.md › Providing feedback` — “Let people cancel motion.” See also `accessibility.md › Cognitive` and `Sources/HomeTunnel/App.swift:164–268`.

## Selected Wi-Fi networks in 1.2.0

Settings shows the switch, a short selection summary and one button for editing networks. The list stays inside a separate sheet so the window height is independent of the number of networks. The sheet measured 424 × 364 pt and grew to 424 × 393 pt for a duplicate warning. The title and buttons use native text styles and the remove buttons have 28 pt targets with the network name in their accessibility labels. These dimensions are design choices. See `sheets.md › Desktop (macOS)` — “Present a sheet in a reasonable default size.”

The picker offers the current Wi-Fi name and checks typed names before saving. Edits stay local to the sheet until Save. See `entering-data.md › Best practices` — “Get information from the system whenever possible” and “Dynamically validate field values.” Native window checks used fictional network names, isolated preferences and simulated provider commands. Light and dark previews covered empty, populated and long lists.

## Verification and limits

Run `.build/debug/HomeTunnel --check-panel` and repeat with `--reduce-motion` to exercise the reduced-motion branch without changing system preferences. The checks post AppKit events to the app, including left and right clicks, bursts spaced 35 ms apart, Escape and an outside click in Settings. They check the icon selection, window opacity, visibility and dismissal. These are synthetic inputs on one Mac.

Contrast values compare foreground and background pixels in the rendered IP and footer regions, converted to sRGB. They describe these sample renders. Live system material varies with the desktop. In 1.1.0 the menu with the Keep Awake control and public IPv4 row measured 328 × 320 pt. The landscape starts at (8, 8) and measures 312 × 144 pt. Settings fits its contents without a scroll view. The Tailscale setup measured 460 × 532 pt, grew to 460 × 552 pt with a login warning, then returned to the initial size. The NetBird setup with multiple warnings grew to 460 × 589 pt. Run the debug executable with `--check-settings` to verify this behavior.

Before and after captures of the native popover with sample data confirmed that version 1.0.1 exposed only 302 × 256 pt of the 328 × 282 pt host. Version 1.0.2 exposes the entire host. Run `.build/debug/HomeTunnel --check-panel` after building the debug app to check that the native safe area contains the host bounds.

The menu and Settings opened with live Tailscale data. Light and dark previews use sample addresses. The test did not exercise VoiceOver, every desktop background, or earlier macOS releases. The pre-macOS 26 fallback uses a fixed rounded rectangle. Run `Scripts/preview.sh` to refresh the previews in `.build`.
