# Nirux for Windows

[Install the unsigned Windows 11 x64 preview](../Apps/Windows/README.md). Keep the DLLs and resources beside `Nirux.exe`. Use a test repository and test credentials in a separate account or VM.

[Connect by QR code](#connect) · [Advanced desktop access](#advanced-desktop-access) · [Build and verify](#build-and-verify)

## Run the preview

Local work requires no Cloud connection. The launcher accepts a native `codex.exe` or the global npm installation with `node.exe`. Claude Code also runs as a local interactive terminal.

**Ctrl+O** opens a trusted Git repository as a space. Enter a title and prompt to start your first task. Each task gets a new branch at the current `HEAD` in a sibling worktree. Uncommitted files stay in the original checkout. You control fetching, pushing, merging and deleting worktrees and branches.

| Action | What it does |
| --- | --- |
| **Ctrl+N** | Start a task with a title and prompt |
| **Agent** | Work with Codex and approve folder access |
| **Shell** | Open PowerShell in the task’s worktree |
| **Changes** | View Git status and a diff against the starting commit |
| **Promote agent** | Pin a task with its Nirux character |
| **Ctrl+P** | Filter the sidebar |
| **Ctrl+J** | Cycle through waiting tasks |

Closing the window ends local processes and discards terminal output. Reopen Nirux to restore your spaces and selected task. After a verified turn, **Resume Codex** uses the saved thread ID. Before then, **Start new session** reuses the initial prompt.

## Local data

Nirux stores local paths, task prompts and thread IDs in JSON under `%APPDATA%\Nirux Windows`. For an isolated run, set `NIRUX_STATE_DIR` to the absolute path of an empty directory.

Electron’s `safeStorage` uses Windows DPAPI for Cloud credentials, the source secret, creation keys and pending writes. Downloaded reply images stay in the state folder’s attachments directory. Delete them after use.

## Connect

Pair this PC without copying a Mac token. The HTTPS server needs the Nirux Cloud PC pairing API v1 with the `spaceSeq` check, the **PCs** web page and a separate Cloudflare Access application for `/pc/*` on the same host.

1. Choose **Connect by QR code**. Enter the HTTPS server and a name for this PC, then sign in with the Cloudflare email PIN.
2. Scan the QR with a phone camera. Without a camera, open **PCs** in the server’s web app and enter the ten-character code. The request expires after two minutes.
3. As the owner, check that the server, PC name and six digits match on both screens. Deny any mismatch. Choose the spaces, decide whether to allow text replies and select **Approve PC**.

The QR opens the approval page. Scanning alone grants no access. If the request is denied, cancelled or expired, request a new code. Nirux never switches to a service token automatically.

### Access and revocation

**Nirux Cloud** shows the server, account, PC ID, spaces and current rights. You can read ordinary threads in the selected spaces. With explicit reply access, you can answer open questions with text. Pairing excludes Lead sessions, attachments, permission decisions, unsolicited messages, local sharing and device management.

If a task changes spaces, Nirux clears the draft even if the task moves back. Select the task again and review the thread before answering. If the connection drops while sending, check whether the reply was recorded before trying again.

- **Reconnect** after restarting or losing Access. Sign in to the same account. The PC proves its identity again with its own key.
- **Disconnect locally** deletes the key on this PC. Pairing again requires new approval.
- To revoke access on the server, open **PCs** in the owner’s browser, match the PC ID if names repeat, then choose **Remove PC** and **Revoke access**. Other devices keep their access.

Each PC has its own P-256 key per server. The main process protects the approved key and the PC’s identity with Windows DPAPI. Sign-in cookies, the polling secret and the session token stay in memory.

## Advanced desktop access

For a compatible server that uses service tokens, choose **Nirux Cloud → Advanced · Service token**. Create a desktop service token using the [Nirux Cloud guide](nirux-cloud.md#connect). Enter the server, Client ID and Client secret. Use HTTPS or loopback HTTP. Each API request sends the token without cookies or redirects.

The sidebar lists authorized sessions. You can message Cloud tasks and answer open questions on other desktops. Confirm permission decisions before sending. Only paired phones can send direct messages to another desktop.

**Disconnect** forgets both tokens and the server’s source key and disables local sharing. Server cleanup may fail offline. Revoke paired phones separately.

### Share a space

**Share** covers the space’s current and future Codex tasks. To exclude a task, mark it private before creating it. The Lead stays private.

Sharing publishes the title, space, status, promoted role and avatar. It also publishes final messages from subsequent verified turns (up to 3,000 UTF-16 units). These messages may contain sensitive information. Terminal output, prompts, source files, origin and local thread IDs stay on your PC.

Turning off sharing closes outstanding waits, retires the address and publishes stopped status. It leaves existing server history intact.

### Pair an iPhone

1. Enable phones, enter the separate phones’ Access token under **Paired iPhones** and choose **Pair iPhone**.
2. Scan the single-use QR code in Nirux on iPhone, compare the code and approve or deny pairing.
3. Use **Revoke** to remove a device from the server. Check the device ID when names repeat.

Pairing an iPhone grants access across the server’s shared spaces, including other computers. **Show agent profiles on iPhone** is off by default. It includes promoted Claude terminals without a journal. Profiles grant no command rights.

### Check delivery

A recorded reply counts as delivered when its journal entry closes. If the connection drops or a command fails after starting, check the thread before retrying. Codex may already have received the message.

A direct message can wait through an outage while the same Codex process stays open. Stopping or replacing the process retires its address even offline. After resuming locally, complete a turn, refresh the thread on the phone and send a new message.

## Implementation and limits

The [Electron app](../Apps/Windows/) uses `node-pty` for ConPTY and xterm.js for the terminal. The sandboxed renderer has no Node or network access. Codex uses a per-launch notification override that leaves global files unchanged. Claude reports process status only.

The preview polls while open. It can reach verified live Codex threads. Remote launch, remote resume, Cloud handoff, editing, a browser column, PR tracking, inline images, uploads and Lead orchestration are unavailable.

PC pairing supports email PIN sign-in at the team’s standard Cloudflare Access URL. Custom login domains, other identity providers and server path prefixes are unsupported. The isolated sign-in window has no access to the app’s controls.

PC replies carry the sequence number of the last `task.space` entry in the complete journal at selection. A move invalidates that `spaceSeq`. The server rejects stale writes with HTTP 409. Nirux never resends them automatically.

The advanced desktop connection probes `/protocol`, reads legacy task lists, publishes spaces from v3 and roles from v7, and negotiates `agentPresence 1` and `directMessagesV1` independently. Protocol 7 calls desktops `mac`, so older iPhone labels may still say Mac. Windows shows **This PC**, **Remote desktop** or **Cloud**. A random alias such as `PC · A7F25B` prefixes published names and stays stable per installation and server. It grants no permissions.

A private per-server source key and increasing revisions identify profile snapshots. The creation key confirms a local journal. Reply delivery checks the worker, worktree notification, original prompt or resumed UUID, task ownership, sharing and target. Codex receives the exact thread through its queue. Nirux never automatically retries an unconfirmed attempt.

## Build and verify

Run these commands in `Apps/Windows` with Node 26.13.0 and npm on Windows. The smoke and PC integration tests need OpenSSL on `PATH` to create a temporary loopback certificate.

```powershell
npm ci --ignore-scripts
npm test
npm run package
node scripts/smoke.mjs --packaged
```

The build verifies Electron’s checksums and copies the x64 `node-pty` binaries and worker scripts into `out/Nirux-win32-x64`. For development, use `npm start` or `npm run smoke`.

The [Windows workflow](../.github/workflows/windows.yml) tests the packaged app with a temporary repository, fixture CLI and loopback Cloud server. It simulates Access redirects and binding cookies, checks DPAPI across a restart and saves screenshots in `out/screens`. DPAPI tests require Windows.

### Test PC pairing locally

Set `NIRUX_PC_FIXTURE` to the root of a nirux-cloud checkout containing `docs/pc-pairing.json` and `apps/api/src/edge/pc-fixture.ts`. Install its dependencies and build its web app into `apps/web/dist`. In `Apps/Windows`, run the contract tests, build the client and test read-only access followed by reply access.

```powershell
npm test
npm run build
node scripts/pc-integration.mjs --read-only
node scripts/pc-integration.mjs
```

The contract tests cover signing, same-name PCs, space changes, replies and selective revocation. Electron decodes the QR and uses a separate browser session for approval. It checks access to one space, loss of the binding cookie, reconnection and revocation. These tests use the in-memory Cloud API and simulated Access identities. They require no live account or certificate installation.

### Other checks

- `node scripts/codex-check.mjs` uses an installed Codex CLI, temporary trusted checkout, isolated `CODEX_HOME` and local Responses fixture to test a notification and queued follow-up.
- For advanced desktop contract tests, set `NIRUX_CLOUD_FIXTURE` to an installed nirux-cloud tree with #39 (`6b0bd995`) and #40 (`1c200996`), then run `npm test`. The in-memory PGlite fixture covers pairing, revocation, offline stops, replacement, lost acknowledgements and disconnect across two PCs, a Mac journal and a simulated phone. CI runs the standalone tests.
