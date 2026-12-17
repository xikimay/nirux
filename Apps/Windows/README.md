# Nirux for Windows

This preview targets Windows 11 x64. Local work needs Git for Windows and a signed-in Codex CLI with `codex queue` on PATH. The launcher accepts a native codex.exe or the standard global npm installation with node.exe. Claude Code is also available as a local interactive terminal. No Mac or Cloud account is needed to work locally.

## Run the preview

Extract the complete Nirux-win32-x64 CI artifact to a writable folder and run Nirux.exe. Keep the resources and DLLs beside it. This development build is unsigned. Use a test repository, a separate Windows account or a VM, and test credentials only.

1. Press **Ctrl+O** and pick a trusted Git repository with at least one commit. A space uses one repository.
2. Enter a title and prompt. **Ctrl+N** creates another task. Each gets a sibling worktree on a new branch at the repository’s current HEAD. Uncommitted files stay in the original checkout. There is no automatic fetch, push, merge or deletion.
3. Interact with Codex in **Agent**. Approve local folder access yourself. **Shell** opens PowerShell in that worktree. **Changes** shows Git status and a diff against the starting commit. **Promote agent** pins a task with its Nirux character. **Ctrl+P** filters the sidebar and **Ctrl+J** cycles through waiting tasks.
4. Closing the window ends local processes. Reopen to restore spaces and the selected task. **Resume Codex** targets the saved UUID after a verified turn. Before a first turn completes, **Start new session** reuses the initial prompt. Terminal output is memory-only. Removing worktrees and branches is manual.

State lives under `%APPDATA%\Nirux Windows`. Set `NIRUX_STATE_DIR` to an empty absolute path for an isolated run. The workspace stores local paths, task prompts and thread IDs in JSON. Cloud credentials, source secret, creation keys and pending writes use Electron safeStorage with Windows DPAPI. Downloaded reply images stay in the state's attachments directory. Delete them after use.

## Connect by QR code

1. Choose **Connect by QR code**, enter the HTTPS server and a PC name, then sign in with a Cloudflare email PIN.
2. Scan with a phone camera. Without a camera, open **PCs** in the server’s web app and enter the ten-character code. The request lasts two minutes.
3. As the owner, check the server, PC name and six digits on both screens. Choose the spaces and whether to allow text answers to open questions, then approve. Deny any mismatch.

**Nirux Cloud** shows the account, PC ID and current grant. Pairing reads ordinary conversations in the selected spaces. It cannot publish local work, access Lead sessions or attachments, decide permissions, send free messages or manage devices. If a task moves to another space, select it again and review the thread before answering. An interrupted reply may have been recorded. Check the conversation before retrying.

After quitting or losing Access, choose **Reconnect** and sign in to the same account. The PC proves possession of its approved key again. **Disconnect locally** deletes that key and requires new approval next time. To end access on the server, revoke the specific PC under **PCs** in the browser. Match the ID when names repeat. Local repositories remain available offline.

Requires Nirux Cloud PC pairing v1 with the space sequence check on replies and a separate Cloudflare Access application for `/pc/*` on the same HTTPS host. This preview supports the Access email PIN flow with the team's standard login URL. Other identity providers, custom sign-in domains and path prefixes are unsupported. The isolated sign-in window has no app bridge. Its cookies, the polling secret and bearer stay in memory. Only the approved P-256 private key, name, device ID and binding to server, tenant, account and Access team go into the Windows encrypted vault. A failed pairing never switches to a service token.

## Advanced desktop access

Existing desktop connections retain their previous behavior. To use one explicitly on a compatible server, choose **Nirux Cloud → Advanced · Service token**. Follow [Nirux Cloud](../../docs/nirux-cloud.md) to create a desktop service token. Enter the server, Client ID and Client Secret in **Nirux Cloud**. Use HTTPS or loopback HTTP. Each API request sends the token without cookies or redirects. Disconnect forgets both tokens and disables local sharing. Server cleanup is best effort when disconnected. Revoking a phone is separate.

- The sidebar lists authorized sessions. Cloud tasks accept messages. Other desktops accept answers to an open wait. Permission decisions require confirmation. Direct sends to another desktop are reserved to paired phones. A recorded reply counts as delivered only after a corresponding journal closure. A lost connection can leave delivery uncertain. Review the thread before retrying.
- **Share** on a space explicitly includes its current and future Codex tasks. Mark a task private before creation to exclude it. Sharing publishes the title, space, status, promoted role and avatar, and final messages from subsequent verified turns (up to 3,000 UTF-16 units). Treat those messages as potentially sensitive. Nirux sends no terminal stream, prompt, source tree, origin, or local thread ID. The Lead stays private. Turning off sharing closes outstanding waits, retires the address and publishes stopped status. It cannot erase history already on the server.
- **Include read-only agent profiles on iPhone** is separate and off by default. This includes promoted Claude terminals without a journal. Profiles never grant command rights.
- With phones enabled, enter the separate phones’ Access token under **Paired iPhones**. Scan the single-use QR in Nirux on iPhone, compare the code, then allow or deny it. **Revoke** removes a device from the server. Pairing grants access across the server's shared spaces, including other computers.
- A direct message can wait through a network outage while the same Codex process stays open. Stopping or replacing that process retires its address, even offline. After resuming, complete a local turn, refresh the thread on the phone and send a new message. A command that started and then failed may already have reached Codex. Check the conversation before retrying an uncertain send.
- Protocol 7 calls the desktop side `mac`. Older iPhone labels can still say Mac. Windows shows This PC, Remote desktop or Cloud. A random alias such as PC · A7F25B is stable per installation and server and prefixes published names only. It never authorizes delivery. A future optional machine field on task summaries and profiles would let clients show platform and alias independently of names, retaining existing owner values and creation-key checks.

## Implementation and limits

Electron keeps the UI, Cloud adapter and process coordination in a single JavaScript project. node-pty provides ConPTY and xterm.js renders the interactive CLI. The macOS shell uses AppKit and the Swift Cloud code depends on Apple frameworks including CryptoKit and Secure Enclave. This target follows NiruxCore's wire contracts and character selection without changing Apple targets. The renderer is sandboxed with no Node or network access.

The advanced desktop connection probes /protocol. It reads legacy task lists, publishes spaces from v3 and roles from v7, and negotiates agentPresence 1 and directMessagesV1 independently. The latter two follow nirux-cloud #40 and #39. A private per-server source key and increasing revisions identify profile snapshots. Disconnect removes that key. A local journal is confirmed with its creation key. Reply delivery additionally checks the worker, worktree notification, original prompt or resumed UUID, task ownership, sharing and target. Codex receives the exact thread through its queue. An unconfirmed attempt is never replayed automatically.

This preview polls while open. It supports live direct delivery to verified Codex threads, without remote process launch or stopped-thread resume. Local resumption needs another completed turn before remote delivery. CLI status relies on a per-launch Codex notify override, leaving global files unchanged. Claude has process status only. Cloud handoff, editing, a browser column, PR tracking, inline image rendering, image upload and Lead orchestration remain outside this preview.

## Build and verify

Use Node 26.13.0 and npm in Apps/Windows. npm ci uses the lockfile. The build downloads Electron with its package checksums and copies node-pty's x64 prebuild and worker scripts.

```powershell
npm ci --ignore-scripts
npm test
npm run package
node scripts/smoke.mjs --packaged
```

The packaged app is in out/Nirux-win32-x64. The smoke test needs OpenSSL on PATH to issue a temporary loopback certificate. The Windows workflow runs the packaged UI with a temporary repository, fixture CLI, loopback Cloud server and DPAPI, then saves screenshots under out/screens. A separate step checks Codex 0.177.4 against the local model fixture. No release is published. For host development, use `npm start` or `npm run smoke` (the DPAPI flow runs on Windows only).

`node scripts/codex-check.mjs` requires an installed Codex CLI. It creates a temporary trusted checkout, isolated CODEX_HOME and local Responses fixture to exercise a real TUI notification and queued follow-up.

For the API contract tests, set `NIRUX_CLOUD_FIXTURE` to an installed nirux-cloud tree combining #39 (`6b0bd995`) and #40 (`1c200996`), then run `npm test`. The tests use Cloud's in-memory PGlite fixture with two PCs, a Mac journal and a simulated phone with an ephemeral P-256 key. They exercise pairing, revocation, offline stops, replacement without a stopped poll, lost acknowledgements and disconnect. The default Windows job runs the standalone tests without this separate repository.

For PC pairing, set `NIRUX_PC_FIXTURE` to an installed nirux-cloud checkout with `docs/pc-pairing.json` and `apps/api/src/edge/pc-fixture.ts`. Run `npm test` to verify the wire examples, two same-name PCs, separate Access audiences, scoped journals, replies and selective revocation against the local in-memory API. This uses synthetic identities. The packaged smoke test simulates Access redirects and binding cookies over loopback HTTPS, exercises DPAPI on Windows and captures the connection, pairing and grant screens. It does not validate a live Access configuration.

With the same `NIRUX_PC_FIXTURE` and its web app built in `apps/web/dist`, run `npm run build` then `node scripts/pc-integration.mjs --read-only`. Omit `--read-only` to grant and test text replies. The test scans the Electron QR, approves it in a separate browser session and checks scoped access, loss of the binding cookie, reconnection and live revocation. It uses Cloud's in-memory API and a test-only HTTPS gateway on a free loopback port. No certificate installation or live Cloudflare account is required.
