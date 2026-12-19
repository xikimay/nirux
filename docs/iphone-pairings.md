# iPhone pairings and notifications

## What identifies the installation

In nirux-cloud v7 (`adf1401b9`), `apps/api/src/main.ts` sets one tenant per API process. The tasks route in `app.ts` lists that tenant’s tasks. A Mac can publish agents into that list. Its identity, a task’s space and the phone’s device ID each have a different scope. The QR carries the server address, a one-time device offer, a secret and an Access service token. It has no deployment ID or Mac name.

The iPhone compares normalized service URLs before claiming a code. It preserves distinct ports and base paths, and retains the original URL for stored notes. Neither the device ID nor the Access token identifies an installation across servers. Two aliases for one service would need a stable server-supplied deployment identifier to deduplicate reliably. In `devices.ts`, `savePush` updates the device for a given tenant and APNs endpoint, so registering two devices against one tenant can displace the earlier registration.

## Storage and routing

The app is the writer of the shared, device-only Keychain item `paired`. Both app and extension can read the original single phone and key. The first edit saves the collection, selected fingerprint and legacy notification policy together using `SecItemUpdate`. A failed write leaves the previous bytes in place. Removing the last pairing retains only an empty collection with legacy routing disabled, since an older alert can still arrive later.

Each pairing owns its signing key, authenticated connection and task list. The app opens all saved keys before publishing any lists. If one fails, the user can retry with the saved collection intact. The note file and images retain the existing namespace derived from server URL and device ID.

Only the selected list has an active notes session. A saved switch replaces the navigation stack and invalidates the previous refresh and pending owner check. Returning to the same task on the first installation starts a fresh session. Renaming, reselecting and a failed selection leave a pending check valid. A remote revocation retires the affected list immediately, even if the app must retry saving the removal.

A thread action keeps its original session through Face ID, photo uploads and token renewal. Switching stops the next upload or command. A late HTTP 401 cannot renew the token or replay a command from a previous session. A successful response still confirms a command already posted, without clearing the new session’s draft or starting a refresh. An explicit retry of that message reuses the original key. A reply from a notification uses its own verified pairing even while another installation is selected.

## Required Cloud change

In v7, the APNs payload in `apps/api/src/edge/apns.ts` carries only `taskId`, `wait` and `opened` beside `aps`. Both grouping and replacement use the task ID alone. The iPhone cannot recover a notification already replaced before delivery. The following additive APNs change is coordinated separately with Cloud.

1. In the APNs branch of the delivery query in `store.ts`, retain the approved device’s public key for the specific subscription. Use the raw 65-byte P-256 X9.63 point including the leading `04` byte. Decode the stored base64url form before hashing.
2. Send a top-level `pairing` string equal to unpadded base64url of SHA-256 over those bytes. It identifies a local key. It grants no access. Keep the existing generic alert, mutable content flag, task ID, wait and opening sequence. Keep task content, URL, names, credentials and key material out of APNs.
3. Set both `aps.thread-id` and the `apns-collapse-id` header to unpadded base64url of SHA-256 over the UTF-8 bytes of `pairing`, one LF byte and `taskId`, with no trailing newline. Retry the same task under the same ID. The local answer notice uses this thread too. Web Push and the phone registration request need no change.

The client accepts an unmarked alert only for the sole original pairing with no intervening addition or removal. Unknown, malformed, retired or ambiguous routes permit no lookup, action or navigation. The extension and background answers verify the local pairing again after network reads. Before exposing a question or answering it they require a unique shared task outside the Lead, a matching journal and an open wait. Allowing a push or merge requires owner authentication in the app.

### Interoperability vector

The public point is the standard P-256 generator. The Swift test `PhonePairingsTests.publicP256GeneratorMatchesCloudVector` uses this same example.

| Field | Value |
| --- | --- |
| Public point, base64url | `BGsX0fLhLEJH-Lzm5WOkQPJ3A32BLeszoPShOUXYmMKWT-NC4v4af5uO5-tKfA-eFivOM1drMV7Oy7ZAaDe_UfU` |
| `pairing` | `aYvqY9xEo0RmP_FCmuoQhC3ye2uZHvJYZrLGwCzcxb4` |
| `taskId` | `task_abcdefghijk` |
| `group` for both `aps.thread-id` and `apns-collapse-id` | `snRHhH_JTX5qp_tVE5BsgqOFMEyz0U5JihA-4XCWbFM` |

## Local checks

Run `scripts/test-core.sh` for the wire format, routing, migration policy and ring actions. Run `NIRUX_PERF_BENCH=1 scripts/test-app.sh 'PhonePairingTests|PhoneTaskListTests|PhoneThreadTests|PhoneDirectTests'` for the phone model and `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer scripts/build-ios.sh` for the app and extension.

To run the app in a simulator, borrow the one this Mac keeps: `scripts/ios-simulator.sh air|se command [arguments]`. The command finds the device's UDID in `NIRUX_SIMULATOR`; put it in single quotes so that your own shell doesn't read the variable first: `scripts/ios-simulator.sh air bash -c 'xcodebuild test … -destination "id=$NIRUX_SIMULATOR"'`. The device comes without the last loan's app and pairing, but with its text size and appearance. A second command waits for the first, and the device shuts down after 15 minutes without a loan. Don't create or delete simulators: each new one makes macOS write crash reports for Apple's daemons.

The [navigation captures](nirux-cloud.md#use-more-than-one-nirux-on-iphone) use synthetic sessions on an iPhone 17 simulator. The model tests inject the network and the owner check. They cover a failed first migration write, cancellation, denial, offline selection, matching task and image IDs, relaunch, a late revocation, an unreadable key, an image upload crossing a ring, and removal through the last pairing.

## Physical iPhone checks still required

Use a development-signed build with the app and extension sharing their Keychain group and test installations that support the payload above. Use synthetic data.

- Upgrade with A already paired. Before adding B, check an unmarked alert and the existing draft. Scan a new QR from a second Mac on A’s service. Verify no second device is claimed and A still rings.
- Deny and cancel B, then approve it by comparing the codes on both screens. Pick the same nickname, task ID, title and wait ID on both installations. Check addresses, spaces, agent avatars and sharing. Confirm an unshared Lead never appears in a preview.
- With B selected, bring A offline. Verify B loads and receives its own alerts. Restore A and rotate the phone’s push token. Verify both registrations. Deliver A and B alerts together, then resend A. Verify B remains visible and the two threads stay separate.
- While replying to B with a photo, answer A from its alert. Inspect both journals. Repeat with two photos and tap A’s alert during the first upload. Verify B keeps its draft and sends no further photo or command. Tap A’s alert from a cold start. Review a push or merge, cancel Face ID, then retry. Switch from A to B and back to A during the owner prompt and confirm no approval goes through. Repeat with A revoked.
- Test locked previews, first unlock after restart, extension timeout, stale and malformed identifiers and legacy alerts after adding and removing B. No ambiguous alert should expose a task or offer actions. Verify a failed reply notice reopens its own installation.
- Remove A from its Mac during a request, then return to B and relaunch. Check B’s drafts, photos, follows, outbox and space. Remove the last pairing. Re-pair and confirm delayed legacy alerts are still inert.
