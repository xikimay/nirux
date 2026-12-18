# Writing Nirux controls

Start with the decision on this screen. Use the same verb and object in the menu, search result, confirmation and help. A button can say **Pair iPhone…** when it opens a sheet. **Allow** belongs after the user compares the codes.

- Put the action first. Use a short label for a switch and put its scope in the adjacent hint. Move setup instructions out of everyday actions.
- Before consent, name the destination, data, audience and consequence. Say what persists after revocation. Keep restrictions, cost, credentials and recovery steps visible when they affect the choice.
- Keep delivery states distinct. A server record confirms receipt by the server. Delivery and subsequent activity need their own evidence. If delivery is uncertain, tell the user where to check before retrying.
- Preserve names, commands, shortcuts and quoted user or agent text. Keep familiar search terms when renaming controls. Check the destination with the keyboard.
- Read the label and hint together as VoiceOver would. Avoid reading the same hint twice. Try the longest state on a compact screen with accessibility text sizes. Keep both choices reachable.

## Pairing and the Lead

| User intent | Where | Effect |
| --- | --- | --- |
| Connect an iPhone | Nirux Cloud › Devices › Pair iPhone… on Mac, or Nirux Cloud › Pair iPhone on Windows | The phone can see and answer shared tasks on that server. |
| Show the Lead | Space Settings › Defaults › Show Lead card on iPhone | Paired iPhones see “Lead” and the space when task sharing is on. The card is read-only, including with Antigravity (agy). |
| Exchange messages | Space Settings › Defaults › Share Lead thread… | Choose one paired iPhone for a running Claude or Codex Lead. The card is optional. The confirmation lists the data stored on the server. |

## Comparing the screens

These samples compare the English UI at `f7c2ef20e` with the revised controls, using simulated data. The Mac panels use their full fitting height at 560 and 680 points wide. The phone is an iPhone 17e simulator at the default Large text size. The paired examples below also show Accessibility 3.

| Sample | Words before → after | Lines before → after | Clicks or taps before → after |
| --- | ---: | ---: | ---: |
| [Mac Cloud pane](images/concise-cloud.png), through opening the QR code with credentials configured | 347 → 214 | 38 → 31 | 1 → 1 |
| [Mac space sharing group](images/concise-defaults.png), turn on the Lead card with task sharing enabled | 212 → 160 | 18 → 17 | 1 → 1 |
| Same group, just the two Lead rows, choose a phone and share a thread | 82 → 57 | 8 → 8 | 4 → 4 |
| [iPhone pairing](images/concise-pair.png), open the scanner | 22 → 20 | 5 → 6 | 1 → 1 |
| [iPhone Lead card](images/concise-card.png), open from the list | 27 → 24 | 8 → 9 | 1 → 1 |

A word is a space-separated token containing a letter or digit. Counts include titles, button labels and sample server or space names, excluding placeholders and system chrome. Each control counts its own rendered lines, even in a shared row. The sharing group ends before Environment and includes the new heading. The Lead rows are a subset. Clicks count controls along each path, including opening the picker and selecting an item. They exclude setup, system permission prompts and scrolling. The Cloud image shows the disconnected state. Pairing still requires comparing codes and approving on the computer.

No clipped labels or unintended ellipses were visible in these samples. On iPhone the extra line separates the computer instructions and the Lead requirements. At Accessibility 3 the [pairing screen](images/concise-pair-large.png) fits and the [Lead card](images/concise-card-large.png) scrolls in both versions. Long names and other device sizes can wrap differently. Accessibility checks cover control labels, help and layout. A spoken VoiceOver session and a physical pairing were outside this comparison.

## Small screens and sensitive actions

On an iPhone SE (3rd generation) simulator at Accessibility 3, the [permission sheet before and after a swipe](images/concise-permission.png) shows the same request. The command wraps. One upward swipe brings both buttons fully into view. The scanner can also require scrolling at this size. The simulator UI test located the controls and read the comparison code as separate digits. It granted no permission.

On Mac and Windows, pairings with the same name show their public device IDs. The row, accessible action and confirmation repeat the same identifier. Tests remove the second of two identically named phones paired on the same day and verify that the first keeps access.
