---
name: Afterquill for Mac
description: Dictation and Setup design for the native SwiftUI app
colors:
  canvas: "#0B1A30"
  panel: "#14263F"
  text: "#ECF4FF"
  secondary: "#ACBED5"
  action: "#96CEFF"
  ready: "#85DFBD"
  attention: "#FFCA8A"
---
# Afterquill · Dictation and Setup

**Design direction for the Dictation home.** The four tiles and their detail pages shipped in v0.1.0-beta.1. The rest is guidance. Open [the interactive study](dictation.html) to explore it. The audio, devices, permission requests and receipt are examples. The study shows the content pane inside the app. Keep the existing native navigation sidebar in production.

## The first five seconds

People should see whether they can speak, which microphone will hear them, and where the words will go. Everything else can wait until they ask.

The current wide layout reserves a 360 pt panel and applies 22 pt padding on each side. That leaves 316 pt before the inner settings margins. Each explanation wraps, and expanding Setup pushes later actions below the fold. At smaller sizes the entire stack moves under the recorder. Both arrangements make the user scan the same instructions.

Keep the quill, ink background and serif status. Spend the newly available space on the actual choices. No accordion on Home. No disabled language menu when there is only one possible language.

## One home, four direct controls

| Control | Value at rest | When opened |
| --- | --- | --- |
| Microphone | Actual input name | Checkmark beside the selected route. Show the device that Auto resolved to and any Bluetooth fallback. Offer refresh and Bluetooth preference here. Never switch input mid-recording. |
| Speech | Parakeet · English | Choose an installed model. For Whisper show a searchable language picker and recent choices. For Parakeet show English as text and a link to change models. Keep model management in Local models. |
| Cleanup | Fillers removed / Keep fillers | Demonstrate the change with one local example. Show the current engine’s switch, optional sounds and a word editor. Give long dictionaries a separate editor. Keep glossary protection separate. |
| Output | Paste directly / Review first / Copy only | Choose delivery, keep on clipboard, Prompt, and suggested edits. Reveal clipboard persistence and rewrite review consequences before enabling. Preserve fallback states. |

Use short nouns, SF Symbols and a current value. Every control must remain understandable without recognizing its icon. Show effective behavior. If Whisper uses Auto, say “Choose English” instead of “Fillers removed”. If direct insertion is unavailable, say “Copy only” even when direct paste is preferred.

## Window behavior

Measure the usable pane **after** subtracting sidebar, toolbar and safe area. These are starting dimensions to validate with native text.

- **Wide, approximately 900 pt or more.** Center the recorder and a 2 × 2 group together. Give controls 360–440 pt, with a 32–56 pt gutter. Cap the combined workspace near 1120 pt. Opening a control replaces the four controls with one detail view. Hold the recorder position steady. Back or Escape restores the same focused control.
- **Regular, approximately 600–899 pt.** Keep two columns only when both fit. Otherwise use a shorter quill above a two-by-two group and open a focused sheet. Never place full settings beneath the recorder.
- **Compact or short.** Shrink decorative art first. Keep Start or Stop reachable, and let only details scroll. Switch to one column for large type or long localized labels. Use ViewThatFits or intrinsic measurements to prevent clipping. The study compresses the wide layout to fit a conversation.
- **History.** Keep two-line previews. Opening a long entry must reserve its real height. At wide sizes, a reading pane is worth testing separately. Preserve search, source, time, Copy and Delete.

## Setup is a state

| Condition | Primary action | Supporting UI |
| --- | --- | --- |
| Ready | Start dictation | One quiet Setup ready control. No checklist in the workspace. |
| No speech model | Choose model | Show size and the download step before requesting a transfer. |
| Microphone blocked | Allow microphone | Explain why once. Open System Settings if permission was denied. |
| Shortcut unavailable | Start dictation | Offer Enable shortcut separately. Keep click-to-record available. |
| Accessibility unavailable | Start dictation | Show Copy only with an Enable paste action. |
| Rewrite model missing | Start dictation | Offer a model in Output only if suggested edits are requested. |
| Listening | Stop | Keep the live indicator and Escape available. Do not rebuild settings or restart capture. |
| Sent | Start dictation | A compact receipt with destination and Copy. Never imply delivery was confirmed without evidence. |
| Paste failed or partial | Copy or Review | Keep the recoverable draft and the reason visible. Never hide warnings behind Setup. |

A healthy Setup opens a bounded status summary. If several steps block recording, lead with the first actionable one. Keep optional features visibly optional. Move typed testing to Review, model memory and diagnostics to Advanced, and recording sound and shortcut training to Settings. Preserve existing keyboard and menu entry points, including deep links to a specific setting.

## Visual and interaction rules

- Use the current theme and semantic system colors. The tokens above describe the dark study. Respect light appearance, increased contrast, reduced motion and reduced transparency.
- Reserve serif type for a short status. Use native system text for controls, approximately 14 pt labels and 12–13 pt values. Prefer a 4 pt spacing scale, clear grouping and a single strong action.
- Use switches for immediate binary changes, checkmarks for mutually exclusive devices, keycaps for gestures and a before/after sentence for cleanup. Use a menu when the option set genuinely needs one.
- Default to a label and value. Add one line when a choice changes privacy, delivery, permissions or resource use. Place longer help in the relevant detail view. Never rely on hover for essential information.
- Keep a receipt only for the current session. Respect history opt-out, secure fields and clipboard policy. Never expose older transcripts on Home merely to fill space.
- Preserve keyboard traversal, VoiceOver names, current values and focus restoration. During recording, Escape cancels recording first. Keep app-wide settings reachable with Command-comma.

## Validation before shipping

Test the same tasks at compact, regular and full-screen sizes, with the sidebar visible and hidden. Verify that choosing the mic, checking the language, editing “ooh”, and restoring a failed paste require no searching through unrelated settings. Check 50 custom words, long device names, missing devices, denied permissions, and a failed download. Confirm users can distinguish “ready to record” from “ready to paste”.

Keep the capture, model, render and paste code untouched. Avoid polling devices on layout changes. Compare paired release-to-insert median and p95 before and after, with the same hardware and model. Investigate a repeatable regression above 0.5% and hold shipment above 1%. The study measures no app performance.

## Research notes

- [Apple Control Center](https://support.apple.com/en-euro/guide/mac-help/mchl50f94f8f/27/mac/27) pairs quick access with item-specific detail. Apply that distinction to the four controls.
- [Apple settings](https://developer.apple.com/design/human-interface-guidelines/settings) and [sheets](https://developer.apple.com/design/human-interface-guidelines/sheets) guide where persistent preferences and bounded tasks belong.
- [Raycast settings](https://manual.raycast.com/settings) make deeper preferences searchable. [Linear preferences](https://linear.app/docs/account-preferences) group durable choices by purpose. Use those patterns for discoverability outside Home.
- [Wispr Flow snippets](https://docs.wisprflow.ai/articles/5784437944-create-and-use-snippets) illustrate a dedicated editing destination for reusable language content.
- [Google Labs DESIGN.md spec](https://github.com/google-labs-code/design.md/blob/main/docs/spec.md) informs the combination of tokens and written rules. The [Raycast](https://github.com/VoltAgent/awesome-design-md/blob/main/design-md/raycast/DESIGN.md) and [Apple](https://github.com/VoltAgent/awesome-design-md/blob/main/design-md/apple/DESIGN.md) files are third-party analyses of marketing sites. Use them for hierarchy and restraint. Native app behavior takes priority.
