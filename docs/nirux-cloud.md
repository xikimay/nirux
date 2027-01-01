# Nirux Cloud

Nirux Cloud runs tasks on your own nirux-cloud server, so they keep going while your Mac is closed. With no server set, Nirux sends nothing to any server, and the command palette doesn't list Open Nirux Cloud.

## Connect

Cloudflare Access stands in front of the server and lets in two kinds of visitors:

- **You, in a browser.** Open Nirux Cloud shows the server's page, where you sign in as the Access application's policy for people asks (your email, for instance).
- **Nirux, from your Mac.** Nirux reaches the server's API with a service token, never with your browser sign-in.

To connect Nirux:

1. In Cloudflare Zero Trust, open Access › Service credentials and make a service token. Copy its Client ID and Client Secret: Cloudflare shows the secret only once.
2. In the Access application in front of the server, add a policy with the **Service Auth** action that includes this token.
3. In Nirux, open **Settings › Nirux Cloud**, type the server's address, the Client ID and the Client Secret, then click **Connect**.

Connect saves the address and the token, then asks the server for its list of tasks. **Test Connection** asks again with what is saved, after a change on Cloudflare's side, for instance. The line under the buttons says how many tasks the server has, or what to check:

- "Cloudflare Access asked for a sign-in": the Client ID or the Client Secret is wrong, or no Service Auth policy of the server's application includes the token.
- "Cloudflare Access refused the service token": it expired, was revoked, or a policy blocks it.
- "no nirux-cloud API at this address": the address isn't the hostname your tunnel sends to the server's api service.
- "Cloudflare reached no server": the tunnel or the server is down.
- "No server answers to …", "… didn't answer": the address, the network, or the server.

The address must start with `https://`. Plain `http://` is accepted only for a server on your Mac (`localhost`, `127.0.0.1`).

To replace the token, type the new Client ID and Client Secret and click Connect again. To use another address with the same token, change the address and leave the token fields empty: the token moves to the new address.

### Set it up with an agent

Ask the agent in a Nirux terminal to get your tasks on your iPhone. It reads where you stand, and a card under **Needs you** takes you through what is left, one step at a time:

1. The server's address. [Install the server](https://github.com/xikimay/nirux-cloud/blob/main/deploy/README.md) first: Nirux doesn't.
2. This Mac's token, as above.
3. A server that pairs iPhones: a recent nirux-cloud that knows the phones' token.
4. The phones' token, under **Devices**.
5. The pairing: scan the code, compare the digits, choose **Allow**.
6. **Show tasks in Nirux Cloud** for the space, which the card asks with what it sends.

The agent hears when each one is done. It never sees the server's address, a token or a pairing code. When Nirux can't reach the server, the agent is told that instead of a step.

## What leaves your Mac

- The Client ID and the Client Secret stay in your login Keychain, under "Nirux Cloud service token". Nirux never writes them to its settings, its logs, or an agent's environment. The fields never show them again; empty, Connect keeps the saved ones.
- They go only to the server you set, with each request. Nirux doesn't follow redirects, so a token that Access refuses never reaches Access's sign-in page. It keeps no cookie or cache from an earlier answer either: each request gets in on its own token.
- Connecting and testing send one request each, for the list of tasks. When an agent reads the setup, and while the card waits for your iPhone, Nirux asks the server whether it pairs iPhones, which ones are paired, and whether it takes the phones' token. Nothing else is sent until you send a task, or turn on Show tasks in Nirux Cloud for a space, or Show all my spaces, or Let paired iPhones start sessions, or Leave a copy of each session on the server (below).

## Show the tasks of a space

Space Settings › Defaults › **Show tasks in Nirux Cloud** (off by default) puts each Claude Code, Codex or Antigravity task of that space on the server while it runs on your Mac. The server's page groups them by space, in the sidebar's order, each with its repository and branch, and shows where its agent stands (working, needs you, idle, stopped), the steps its agent takes as it works, what the agent says at the end of each turn, and that turn's end as a question any screen can answer (for Antigravity, send a message from a paired iPhone instead). The agent keeps running in its terminal here. With Nirux in the background, the page stays current every 2 seconds while the agent works, takes each turn's end at once, reads answers as below while the agent waits on you (those more than 30 seconds apart once macOS lets Nirux run), and otherwise looks every 30 seconds, or later while macOS lets Nirux nap (a Codex turn starting, for one). Settings › Nirux Cloud › **Show all my spaces** does the same for every space at once, and each space's switch shows on while it does; turned off, each space's own switch decides again.

Nirux submits an answer from another screen when Claude is waiting at an empty prompt. It counts as given once Claude took it. If nothing confirms that, the question closes on the phone without delivery, and the Mac tells you to check the prompt, unless you pressed Enter there yourself. An answer whose first visible character is `/`, `!`, `&` or `#` (full-width ones included) isn't typed: Claude would run it as a command. One longer than 8,000 characters is cut there. A draft at the prompt holds it; a prompt you send first leaves that turn's end, and the answer is never typed. Using Ctrl-G to edit a prompt or Ctrl-Z to suspend Claude keeps its question open. After either shortcut, or if you have a draft, the task row says “Answer from Nirux Cloud waits · Paste it”. Click **Paste it** once Claude has the terminal back. The answer is inserted into the current draft. Edit it if needed and press Enter to send it. At relaunch, a question whose Claude or turn has ended closes unanswered. If a paste may have stopped partway and its Claude is still running, the original question stays open even after the turn ends. An answer inserted with **Paste it** stays given even if you have yet to press Enter. Nirux reads a task's journal once after each launch, then only while its agent waits at a turn's end: every 2 seconds at first, then every tenth of the time the question has waited, every 5 minutes at most.

An answer to a Codex task goes into Codex's own queue (`codex queue`), never typed: Codex starts it once that conversation is idle, and leaves what you type alone. Only the turns of the conversation Nirux started Codex with, or that `codex resume` names, end on a question: a `codex` you start yourself without a prompt shows without them. The same answers are refused as for Claude. Nirux hands an answer to Codex once: one Codex doesn't confirm within 30 seconds counts as given; one still on its way when Codex quits, or Nirux with it, goes with Codex, and its question closes unanswered with the task; one Codex refuses, or that Nirux can't hand over as Codex quits, isn't delivered, and the next answer to that question may go. A prompt you send at the Mac while Codex picks up an answer, a few seconds, goes first, and the answer starts after that turn.

An Antigravity task shows on a server that advertises `agyThreadsV1`; on an older one, a promoted agent keeps its profile without a thread. Its status is idle once its turn is over, on its answer, an error or Esc. It needs you only while a dialog waits in its terminal, which only the Mac can answer. `/new` goes on in the same thread, with the new conversation's steps; before agy 1.6.0, only its status shows until `agy` starts again. An `agy` that doesn't report its state (`AGY_CLI_OSC7501=off`) shows its steps, without final answers.

For each task, the server gets its title, its repository's origin address (a GitHub or https origin, without credentials) and the branch checked out when it first shows there, its space's name and place in the sidebar (from a server that speaks protocol 3), its agent's status, Claude's conversation ID, when each turn ends, and the turn's final message: for Claude, as Nirux reads it for turn-end alerts, at most 3,000 characters, and only from a Claude on the account Nirux's own `claude` uses; for Codex, the last message its turn-end notification carries, at most 3,000 characters; for Antigravity, the last message of the turn in its conversation's transcript, at most 3,000 characters. From a server that speaks protocol 4, it also gets each turn's steps as they land: each tool Claude's main conversation calls, or each command, file change, web search or page, MCP tool and image Codex's thread completes (read, never written, from the session file Codex keeps open in `~/.codex`: one it started from the start of its latest turn, one it resumed from where it ended), or each tool Antigravity calls (read, never written, from its conversation's transcript in `~/.gemini/antigravity-cli/brain`: its latest turn on, and none from before this `agy` started), with a short target (a file's path, from your home folder outside the task; a search's pattern or query; a subagent's description; a shell command's program without its arguments; an address without its query), and what the agent writes between two calls, which may quote what it read, at most 2,000 characters each; the turn's final words come only as its message. In a step as in a final message, a line that looks like a secret (a known kind of key, a variable as `API_TOKEN=…`, or `api_token=…` when the value has 8 characters or more, a letter and a digit among them) is withheld. Never what a tool returned, what you type at the agent's prompt on this Mac, its terminal, or the rest of the conversation. Not shown yet: tasks of other agents, and permission requests. A task you close or send online, or every task of a space once neither switch shows it, shows there as stopped, its open question closed unanswered; Nirux keeps trying until the server takes it, across relaunches, for a week at most. Set another server and each task starts over there; set none and each stops showing. Either way it says it stopped on the old one while Nirux still holds that server's token: Settings › Nirux Cloud forgets it on a switch or a disconnect when no task is online there, and the old server then keeps the last state it got. A task shown again after its switch was off starts over as a new task. A task the server no longer takes from this Mac (deleted there, taken by another owner, or its start refused) isn't sent again. A question already open when the switch goes on shows without Claude's message. A server from before tasks ran on a Mac (protocol 1) shows none, one from before spaces (protocol 2) shows them without their space, and one from before steps (protocol 3) without their steps; Nirux asks either again every 10 minutes or when you connect or test the server in Settings. A token Access turns down stops every task of that server for 10 minutes, or until Settings › Nirux Cloud checks one, and Space Settings says so by the switch. While a task can't write, it keeps its newest status and space, its last 20 messages, its last 100 steps (the next ones written count those it dropped) and its open question.

### Follow and answer sessions on iPhone

The current space opens with its **Agents**: the Lead first, then each promoted agent under its own name. A lock marks a profile without a conversation. Tap **Agents** to fold or open the panel. While a session needs you and its card doesn’t fit on the screen below the open panel, the panel folds by itself, until you tap it. An orange bubble stays visible when one of them needs you.

**Sessions** lists the other tasks. Tap the title to show those that need you, the ones you follow or your drafts. Stopped sessions are under **History**. Search covers every space and the history. So do **Drafts** and **History** in the **…** menu, for the selected Nirux.

| Agents and sessions | Reply in the thread | Spaces and shortcuts |
| --- | --- | --- |
| ![The Lead first, then five agents and a session with its question](images/iphone-home.png) | ![A quoted line and a reply in the thread, with the destination above the keyboard](images/iphone-reply.png) | ![Two sessions named Paper, in Design and in Studio](images/iphone-spaces.png) |

**Reply** opens the thread at the question with the keyboard up. **Read thread** opens it at the same question without the keyboard. The line above the text field names the space, session and agent that get the answer. The reply arrow beside a passage quotes its first line. Remove the quote and your text stays. If the question closes before you send, your text stays with it: only you can start a new message. A question shows **Answered** once your reply reaches the agent. A permission request has its own sheet. **Leave pending** closes it without an answer.

Tap the space name, or the title of a thread, to change space or open a recent session. Coming back to a space reopens the thread you left there. When a thread belongs to another space, the name beside the back arrow is the space you return to. Text and photos stay with the question or conversation you wrote them for, even when two sessions share a name.

The app follows the iPhone’s language: French, or English for every other language. Notification text and what your agents write stay as sent.

### Use more than one Nirux on iPhone

Each Nirux Cloud installation has its own list of sessions and spaces. Two Macs connected to the same Cloud account share that list. Pair the iPhone once for both Macs. Use the same Cloud address on each Mac, since the phone can’t tell whether two different addresses are aliases for one installation.

Your existing pairing stays on the iPhone when you update. To add an independent installation, open **… › Add a Nirux**. On the other Mac, open **Settings › Nirux Cloud › Devices › Pair iPhone…**. Scan the QR code, compare the six digits and choose **Allow** on the Mac. Cancelling or denying the request leaves the previous pairing selected.

The new Nirux opens after approval. Its address is the default name. Use **… › Rename This Nirux** to give it a name on this iPhone. Tap that name above the space to switch, even when the current server is offline. The picker shows the addresses as well as custom names. Nirux remembers your last selection and keeps the selected space, follows, drafts, attachments and messages separate for each installation.

| Studio | Choose a Nirux | Home |
| --- | --- | --- |
| ![Studio sessions with Agents first](images/iphone-pairings-studio.png) | ![Home and Studio with server addresses and Add a Nirux](images/iphone-pairings-choose.png) | ![Home sessions after switching installations](images/iphone-pairings-home.png) |

To remove one pairing, select it and choose **… › Unpair This iPhone**. Check the address before confirming. Its local drafts and queued messages are erased. If the server can’t be reached, also remove the iPhone in **Devices** on that Mac. With one pairing left the installation switcher disappears.

A notification with a known destination opens its original Nirux. Answering directly from a notification leaves your selection alone. Older Cloud servers send notifications without a pairing identifier. These keep their actions only while the original pairing has always been the only one. After you add a second Nirux or remove a pairing, unmarked alerts stay generic. Open the correct Nirux yourself to respond. See the [notification contract and device checks](iphone-pairings.md).

### Promoted agents on iPhone

In a space already sharing tasks, open **Space Settings › Defaults** and turn on **Show agent profiles on iPhone**. This choice is saved for that space. It starts off even when **Show all my spaces** is on. It covers promoted agents only. The Lead has a separate switch.

On a server advertising `agentPresence: 1`, the Mac shares the workspace ID, current name, space, character, recognized CLI and known status of each promoted agent. A rename, a new face or a different terminal updates the same profile. A confirmed Claude or Codex journal opens the existing task. Without a compatible journal, tapping the agent opens a read-only profile with a reason. Profiles carry no messages or terminal history and allow no commands. [Older clients](images/iphone-agents-legacy.png) and older servers keep the journal list.

The iPhone checks the server, pairing, Mac, workspace and task ID each time it opens a linked conversation. If the Mac associates that agent with another task, the old link stops working. Drafts, photos and queued messages stay with the original task, even when the new one has the same name and character. A stopped Mac agent can [resume in its existing thread](images/iphone-agents-resume.png) only when the Mac and server confirm the same target through `directMessagesV1`. A different target leaves a [read-only profile](images/iphone-agents-mismatch.png).

Turn off the profile switch to remove the profiles and keep sharing the same journals. Turning off sharing for the space also removes its profiles. Demotion or closing the workspace removes the profile on the next successful update. If the Mac cannot reach the server, profiles expire after two minutes without a fresh update. The home then says that the Mac is away. It names it and says since when if the server knows no other Mac and this one lets paired iPhones start sessions. On a server advertising `machinesV1`, the away Mac's agents stay on the home, dimmed, with their threads: a message waits for the Mac. They leave the list after 30 days without a word from it. The phone drops these profiles when a list request fails or the pairing ends. During a temporary loss of presence, the phone keeps local drafts and following preferences for the original journal.

| Before consent | After consent | Read-only profile | After revocation |
| --- | --- | --- | --- |
| ![Four shared Claude journals](images/iphone-agents-before-consent.png) | ![Five promoted agents](images/iphone-agents-five.png) | ![Antigravity profile](images/iphone-agents-card.png) | ![The open profile disappears](images/iphone-agents-revoked.png) |

### Show the Lead on iPhone

On the Mac, open **Space Settings › Defaults** for a space with a Lead. Check that the space already shares tasks and that the server shown is the one you want. Turn on **Show Lead card on iPhone**. This starts off on upgrade, even with **Show all my spaces** or agent profiles enabled. You can show the Lead without enabling other profiles.

![The two independent switches in Space Settings](images/lead-card-settings.png)

With only the card enabled, paired iPhones see **Lead** and the shared space. The Mac sends a stable card ID specific to this space and server. The Lead’s session name, terminal, activity, permissions and conversation stay on the Mac. The card has no journal, reply, command or message destination.

Turn the switch off to remove the card on the next successful update. Turning off task sharing for this space clears the choice too. If you only turn off **Show all my spaces**, sharing pauses wherever the space’s own switch is off. You can still revoke the Lead choice there. A different server needs its own opt-in. The previous server’s copy expires after two minutes without an update.

On protocol 7 with `agentPresence: 1`, [iPhone build 7](images/iphone-lead-build7.png) shows a generic card with “Unknown CLI” and “Status unknown”. The updated app recognizes the reserved `lead-` ID prefix and shows the Lead star and read-only label. Servers without agent presence show no card.

| Four Claude agents and Antigravity | Lead enabled | Read-only card | After withdrawal |
| --- | --- | --- | --- |
| ![Five agents](images/iphone-lead-five.png) | ![Six entries](images/iphone-lead-six.png) | ![Lead in Studio](images/iphone-lead-card.png) | ![The open card is unavailable](images/iphone-lead-revoked.png) |

### Talk to the Lead from one iPhone

Start Claude, Codex or Antigravity in the space’s Lead. On the Mac, open **Space Settings › Defaults › Share Lead thread…**. Check the space and server, select the approved pairing by name and device ID, then choose **Share Thread**. This requires a protocol 7 server with `phones`, `directMessagesV1` and `leadConversationV1` enabled. Each space needs its own approval, given once: the share stays on until you turn it off. The card, task sharing and **Show all my spaces** leave this switch off.

You can share Leads from several spaces with the same iPhone, including a space without a repository. For example, sharing a Personal Antigravity Lead leaves a Nirux Codex Lead on that phone.

Antigravity needs a server that also advertises `agyLeadConversationV1` and an updated iPhone app. The updated app requests `GET /leads?agy=1` when the server supports it. Older iPhones, including build 13, keep their Claude and Codex threads through `GET /leads`. Update the iPhone app to open an Antigravity Lead. The `agyThreadsV1` setting for ordinary tasks is independent.

If the Mac hasn’t identified the Antigravity conversation yet, finish a turn on the Mac. A turn in progress when sharing starts or resumes stays private. The Mac shares only a completed final reply it can match to a new user submission. If it can’t verify a reply or the privacy filter blocks it, the reason appears under **Share Lead thread…**. You can answer questions in final replies from your iPhone. Antigravity’s interactive dialogs require the Mac.

While Antigravity works, messages for the Lead wait on the server. The Mac checks access before pasting and again before pressing Enter.

The selected pairing sees one starred **Lead** in the space, even with the card enabled. Other pairings can still see the card if you enabled it. The server stores the space, the Lead’s CLI and status, new final replies to user prompts, questions and the phone’s messages, answers and photos. Review what the Lead can access before sharing. A reply can include sensitive information. Mac prompts, earlier turns, terminal history, tool activity and internal notices stay on the Mac.

Open the star to read the thread and send messages or photos. The Mac waits for the same Lead to be ready. Use **Reply** for a particular open question. A free message leaves the question unanswered. The Lead can direct other tasks with its existing permissions. Local approval dialogs stay on the Mac. The phone checks the owner before allowing a push or merge in a shared permission request. The phone refreshes the conversation while you use the app. It receives no push notifications for this thread.

If a [Mission message waits](missions.md#when-a-message-waits) at the Lead’s prompt for ten minutes, Nirux can ring once through the shared task whose message has waited longest. Its agent must be available and idle. If that task is busy or there’s no shared sender, the alert appears only on the Mac. For a message held at a shared worker’s prompt, Nirux uses that worker’s own thread. The usual push settings and delivery delay apply.

The notice identifies Nirux as its author and gives the time, reason and action to take on the Mac. Neither the held text nor the Lead’s conversation goes into it. The wait closes when the hold ends. Dismissing the notification only hides it on your iPhone. The phone offers **Reply** on the latest question, so the notice can take the place of an earlier question. Nirux discards replies addressed to the notice on the Mac. A separate message sent to the task still goes to its agent.

If the Mac hasn’t offered delivery for two minutes, the thread stays readable and sending pauses. A fresh offer from that same Lead lets you send again. Check **Drafts** for messages that never left this iPhone. When a send has started and its receipt is missing, the phone shows **Delivery unconfirmed** and waits for journal evidence. It won’t resend the message automatically.

Turn sharing off to block new delivery on the Mac immediately. The phone loses server access when the server receives the withdrawal. Offline withdrawals retry when the Mac can contact that server again. A paste already underway can leave text at the prompt, and a message already handed to the CLI cannot be recalled. Check the original session if delivery is uncertain.

The Mac keeps your choice for the space, the server and the pairing. Quitting Nirux stops delivery at once. Once Nirux is back and has identified the Lead again, the same thread resumes with no question asked, also after an update or when the Lead’s agent restarts, resumes or starts a new conversation. Meanwhile the settings line says **Paused** and why, and the iPhone can read the thread but not send.

After a new conversation, the thread says that the Lead may not know what was said above. A message sent to the earlier conversation and still waiting is declined. One waiting for the same conversation is delivered once. A question left open by the restart closes, and a late answer to it reaches nothing: send it as a message instead. The reply of a turn that the restart cut short stays on the Mac. The iPhone keeps the space name and order the thread started with, until you share the Lead again.

The share ends when you turn it off, when that pairing is removed or no longer approved, when you change servers, or when the space has no team or no Lead. Sharing again then needs a fresh approval and starts a new thread under the same star. A Lead that switches to another CLI also gets a new thread, with no new approval. Unsent drafts and their photos remain isolated on this iPhone under the original pairing and journal. The new thread cannot read or send them. Find them under **… › Drafts › Closed threads**, where you can copy the text or delete the draft, but not send it. A message that may not have arrived shows there too, as does an answer sent without a receipt, with what this iPhone last knew of it. **Message declined** never reached the agent. **Delivery unconfirmed** was sent without a receipt. **Still queued when last read** may have reached the Mac since: a closed thread can’t be read again. Check the Mac before writing one of the last two again.

### Start a session from a paired iPhone

On the Mac, open **Settings › Nirux Cloud** and turn on **Let paired iPhones start sessions**. It is off by default, and belongs to the server set there: another server needs its own approval, and the one you leave hears that this Mac stopped. Every iPhone paired with that server can then start Claude or Codex in the spaces you share, with the permissions those sessions have on this Mac. This requires a server advertising `macStartsV1`.

The Mac sends its name and, for each shared space, the names of its repositories and the agents it can start there. A server advertising `machinesV1` also gets each repository's origin address (a GitHub or https origin, without credentials) and the branch **⌘N** starts from, read again every 10 minutes: what a machine of that server needs to clone it. A folder inside a repository goes without them. Paths stay on the Mac. With the switch off it sends its name and “off”, when it already shares something, so the iPhone can say which switch to turn on.

On the iPhone, tap **+** above the agents. Pick the space, and the repository and agent when there is a choice, write the request and press **Start**. The thread opens once the session’s agent is up. The **+** appears once the server takes starts. If nothing can start, the screen says why: the switch is off, the Mac can’t be reached, or it shares no space. Your words stay on the iPhone.

On a server advertising `machinesV1`, a session can also run on one of its machines, with the Mac closed. **Runs on** lists the Mac when it is awake and each machine with an agent ready. A machine works on a fresh copy of the repository taken from its origin, so what you haven’t pushed isn’t there. It can also start in a new folder. The screen names the repositories it has no address to copy from. If the Mac goes away while you write, or a machine can’t copy the repository, the screen asks you to choose: a request never changes place by itself. A machine takes the request at once or says why it refuses. The thread then shows the machine’s name, and **Away** once the server no longer hears from it.

A request waits two minutes for the Mac, then expires. The iPhone saves it before sending and only sends that same one again, so a lost answer never starts two sessions. You can write another once the Mac refused it, you cancelled it or it expired. If the iPhone says to check the Mac, the session may have started there: look before asking again.

A session starts as **⌘N** starts it: in a worktree of its own, or a new folder for a space without a repository, reporting to the space’s Lead if it has one. It opens behind what you are doing, in the space chosen on the iPhone.

Nirux must be open and the Mac awake: Nirux asks the server every 10 seconds, in the background too, and the server drops a request after two minutes. A request starts at most one session. If Nirux quits before the start began, the request is refused. If it quits once the start had begun and no session is there at relaunch, the request ends as uncertain: check the Mac for a leftover worktree before asking again. Nirux never starts it twice. A refusal names no folder: the Mac shows why it couldn’t start.

### Leave a copy of each session on the server

On the Mac, open **Settings › Nirux Cloud** and turn on **Leave a copy of each session on the server**. It is off by default and shows once you share a space with a server advertising `copiesV1`. It belongs to the server set there: another server needs its own approval. The copies are for going on with a session while this Mac is closed, from an iPhone (below).

The text under the switch names the agents it covers: Claude, and Codex and Antigravity on a server advertising `codexCopiesV1` and `agyCopiesV1`. Turning it on says yes to those it names. If you turned it on when it named Claude only, no Codex or Antigravity session leaves a copy until you say so: Nirux asks once, at the first turn’s end that would leave one, and Settings shows the same choice until you answer. **Not Now** keeps the copies to Claude. To include the others later, turn the switch off, then on.

At each turn’s end, each session it covers, in the spaces you share, leaves:

- Its whole conversation, as its CLI keeps it: your prompts, the agent’s answers, the commands it ran with their output, and the files it read, secrets included. After the first copy, only the new lines go, except Antigravity’s, which go whole each time. What Antigravity keeps beside the conversation (plans, pictures) stays on the Mac.
- For Claude, the text files of the project’s memory folder.
- Its code. From a repository: origin’s address, the branch, the commits origin lacks, and the files changed or added since, committed or not. From a task without a repository: its files.

Files git ignores stay on the Mac, `.env` and build folders for example, unless they were committed. The files of a repository inside the code stay too. A submodule goes as the commit it is at, for the server to fetch. Nirux tells you when a copy lacks files that way. The server can read the copy: it is not end-to-end encrypted. Each copy replaces the code of the last one.

Nothing leaves while the agent works. If you send a prompt while Nirux reads the copy, that copy is dropped and the next turn’s end leaves another. If the network or the server fails, Nirux tries again until the copy goes or the next turn starts. Any other failure gets one more try, then Nirux says why, once per space and reason. It can’t leave one without an origin remote, during a merge or a rebase, with a new file kept in Git LFS that isn’t on origin yet, or past 24 MB compressed for the code or for the conversation. A Codex started without a message leaves none either: Nirux can’t tell which conversation it runs, and says so once per space. Nor does a Codex conversation forked from another: its file leaves out what was said before the fork. The copies are of the conversation the session started with: after `/new` in Codex, the turns of the other one leave none, and Nirux says so. Antigravity’s are of the conversation on screen, after `/new` or `/resume` too, as [Nirux’s hook](agent-status.md#status-hooks) names it at each answer. A turn stopped with Esc has no hook: it leaves a copy when the conversation Nirux knows got something since its last one. A `!command` writes in no conversation and leaves none: the next answer’s copy has the files it changed. With that hook turned off, Nirux can’t tell which conversation an `agy` started without `--conversation` is in: it leaves no copy, and Nirux says so once per space. One started with it leaves copies of that conversation only.

When you turn the switch off, close a session or stop sharing its space, a copy on its way stops, and Nirux asks the server to remove the one it holds: the conversation, the notes and the code. It asks until the server says yes, also after a relaunch. Until then, **Settings › Nirux Cloud** says how many copies are left to remove. A session that a machine went on with keeps the copy it started from. If you connect to another server, Nirux keeps the former one’s token until its copies are removed. Turn the switch off before you disconnect: without its token, this Mac can’t ask any more.

A session runs in one place. Once the server says that one of its machines went on from a copy, the Mac stops its own agent for that session, even in the middle of a turn, and leaves no more copies of it. Words you typed at Claude’s prompt stay: Claude stops when you send or delete them, and the row says so until then. Nirux can’t read the prompts of Codex and Antigravity: once you typed there, they stop when you send it or quit them. Any other program running in that terminal by then is left alone, and Resume Here asks you to stop it first. The row says **On Nirux Cloud**, with **Resume Here**.

Resume Here brings back the machine’s conversation and code, as below. What this Mac did after the copy the machine started from isn’t mixed in, nor lost:

- In a repository, its commits, what was staged and the changed files go to a new branch, `nirux/aside/<title>-<number>`. Your branch then takes the machine’s work.
- For a task without a repository, its files go to a folder beside the task’s, `<folder> aside <number>`.
- What was said here goes to a conversation of its own, which `claude --resume`, `codex resume` or `agy --conversation` reopens. One you started here meanwhile, after `/clear` for example, stays as it is.

The machine’s conversation then takes the place of this Mac’s in the file its CLI reads. Codex’s is only added to: once more was said here, the machine’s comes in beside it under an id of its own. Nirux touches no Codex or Antigravity conversation that a program still has open: the row names the program’s process, and **Retry** goes on once you quit it. If the agent ends at once when it starts again, as an older CLI than the machine’s may, the row says so and **Start again** tries once more.

Once the agent is back and has nothing else to say, the row says that this Mac’s own work is kept apart, and **Show It…** names each branch or folder and each conversation. Files that change here while the session comes back stop it: try again, and they are kept apart too. The machine’s work comes back to the branch the session was on: with another branch checked out here, Resume Here asks you to switch first and changes nothing.

If the server no longer has the session, Resume Here says so and the row offers to restart its agent (**Restart Claude**, for example): it goes on here from this Mac’s own conversation and files, as a new session for the server.

### Go on with a session while the Mac is closed

On a server advertising `machinesV1` and `copiesV1`, the thread of a session whose Mac is away says when its last copy left, over the message field. **Continue on** sends the session to a machine of that server that has the same agent ready; with several, you choose. It shows only once the Mac has left a copy, and never for a Lead, which works with its Mac’s own tools.

![A session whose Mac is away, with Continue on](images/iphone-continue.png)

The machine goes on from that copy: the conversation, the memory and the code as they were at the end of that turn. If the Mac did more before it went away, the bar says that the rest stays on the Mac. Messages that waited for the Mac go along, in order. One that hasn’t left the iPhone holds the session back: send it again or cancel it first. What you are writing stays in the message field. The thread keeps its history, and then shows the machine’s name.

The server has the last word. It refuses while the Mac answered within the last two minutes, or when a newer copy arrived meanwhile: the bar says which, and you can try again. A lost answer never moves a session twice. When the Mac is back, it stops its own agent for that session, and Resume Here brings the session back to it, as above.

### Share live agent text from this Mac

When the encrypted link is available, **Settings › Nirux Cloud › Share live agent text from this Mac** lets an authorized iPhone see new writing while it watches a shared task. This switch starts off and applies to this Mac and server. It grants no keyboard access or permission to start sessions. Lead conversations are excluded.

First pair your iPhone as usual. On a server with `nirux.screen.v1`, turn on sharing above. In **Devices**, choose **Live Text…** beside the phone, then **Show Code**. On the iPhone, select this server, choose **Add a Nirux** and scan the code inside Nirux. Choose **Allow** on the Mac. Enter the six digits on the iPhone and tap **Link This Mac** within two minutes. Keep the code private.

Each phone needs its own approval. A phone can watch one Mac per server at a time. To change Macs, link the new one and remove the old approval on the previous Mac. **Live Text… › Remove Live Access** on Mac or **Remove Live Text Link** on iPhone leaves ordinary pairing intact. Turning off sharing pauses access for every phone on this Mac.

Open the thread on the iPhone while the agent is working. Live text requires the current Mac conversation to accept messages and offer Stop. Leaving the thread, locking either device, or putting Nirux on the iPhone in the background clears it. The saved conversation still arrives through the journal.

The preview starts with the next words from Claude Code, Codex or Antigravity. It can miss words while the terminal redraws or the journal catches up. The Mac reads only active rows, keeps the preview in memory and clears it when the turn ends, the Mac locks or the session can no longer be verified. Scrolling back on the Mac does not share the scrollback. **Visible text can contain secrets.** Nirux withholds likely credentials, but cannot recognize every secret.

### Messages from a paired iPhone

On a server advertising `directMessagesV1`, a shared task can take messages between questions, and while its agent works. The Mac publishes a random address after it identifies the worker and its Claude session, Codex thread or Antigravity conversation. A card alone, a second terminal and an unconfirmed conversation have no address. Older servers and Macs keep their existing answer controls. A message never answers a question or a permission request.

The iPhone keeps drafts and images separately for each conversation and each question. Sending moves a draft into the protected outbox for this pairing. A cut leaves the same ID in the outbox until the journal or a receipt confirms it. The Cloud keeps messages in order while the Mac is away or the worker is busy. Cancel takes effect once the Cloud confirms it. After the Mac claims a message the phone can no longer withdraw it.

If **Message declined** appears for a message that never entered the journal, choose **Save as Draft** to keep its text and photos on this iPhone. Find it again under **… › Drafts › Recovered messages**. Your other drafts and replies stay separate. Replace or remove any missing photo before sending. Only pressing Send creates a new message, and the original conversation and send mode must still be available.

To clear the declined message instead, tap the trash icon and confirm **Delete from This iPhone**. The iPhone keeps the final receipt and any photos used elsewhere. This leaves the server journal alone.

The Mac checks the conversation, sharing, terminal reader and prompt again before delivering. A Claude or Codex at work gets the message in its running turn. Nirux pastes it at the empty prompt, then presses Enter only if no dialog, key or turn end came in between. Otherwise the text stays at the prompt, unsent: the Mac says so, and the phone shows **Left unsent in the prompt · check on Mac before resending** when Nirux can read it there, as in Claude’s prompt, or else that it can’t confirm delivery. With a draft, a dialog or a screen Nirux doesn’t recognize, and in a turn that a wake began, the message waits for the end of the turn. If something comes up just as the Mac claims the message, Nirux types nothing and waits up to 5 seconds for what passes by itself: output still being printed, hooks not read yet, a key just typed. A dialog, a draft or an agent no longer in front of its terminal doesn’t pass: at rest, the phone shows **Message declined** at once; in a running turn, after those 5 seconds. Codex then receives the text through its own queue. Claude must have an empty prompt and accept the entire paste. Nirux presses Enter once the prompt shows the message, and at rest again while it still does: Claude ignores the key while it reads a picture. The phone shows **Delivered to agent** once Claude confirms that it took the message, or Antigravity starts its turn. For a Codex at work, which says nothing before it reads the message, it means that Nirux pressed Enter. Without that confirmation within 5 seconds (20 for Antigravity, or a Codex you stopped), the phone shows that the message was left unsent or can’t be confirmed, as above, and the Mac tells you to check the prompt, unless you pressed Enter there yourself. A separate update says that the agent went on with the message. If a paste stops partway, Codex times out or the Mac restarts with a claim outstanding, check that session before sending anything again. Nirux will not replay the message.

Beside **Message declined**, the phone says why when the Mac knows: the agent was asking something, a draft was in the prompt, the agent was busy or not at the front of its terminal, or the turn was already over. The server must advertise `directInterruptV1` for the Mac to send a reason.

An Antigravity at work is never typed to: its dialogs take an Enter before they show. Nirux leaves the message for the hook Antigravity runs before each call to its model, and the phone hears that the agent went on with it once its conversation shows it. If the turn ends first, Nirux types the message at the prompt, with the same checks as above. A draft there, an error or a Stop gives **Message declined** instead. A Stop in the instant the hook took the message leaves the delivery unconfirmed. An Antigravity whose Nirux hooks are turned off gets its messages at the end of its turns.

On servers with `directHoldingV1`, the Mac keeps the conversation address current while the message waits for Antigravity’s hook. It can still receive a **Stop** for that turn if the server supports `directInterruptV1`. The Mac checks for a dialog and verifies that the same turn is running before sending Esc once. Only an idle report from that turn confirms the interruption. On older servers, the Mac waits for the message to settle before checking again.

A stopped Claude or Codex worker offers **Resume and Send** only when the Mac can identify the saved session and its file. Nirux requests that session explicitly, then verifies it again before giving it the message. An unavailable or different session cannot receive it. A change of owner closes the old queue.

The Mac keeps its address across a network outage while the same process runs. If a replacement process opens the same session, the Mac saves a new address before offering delivery. This protects queued messages even when the server missed the stop.

### Photos from your iPhone

The button beside the message field offers **Take Photo**, **Photo Library** and **Choose from Files**. A message or an answer takes up to four images, with or without words, whether it goes to an agent or to the Lead. **New Session** and a reply typed in an alert take only text: open the thread to add a photo.

| The menu | Ready to send |
| --- | --- |
| ![Choose from Files, Photo Library and Take Photo over the message field](images/iphone-photo-menu.png) | ![A photo above a message being written](images/iphone-photo-ready.png) |

- **What leaves the iPhone:** a copy of at most 2,000 pixels a side and 1 MB, without the place, time and device the camera noted. Nirux doesn’t add the photo you take to your photo library.
- **Where it goes:** to your Nirux Cloud server, over the connection the message takes. The server keeps it with the task’s conversation. Your Mac then downloads it.
- **On the Mac:** a private folder among your account’s temporary files, outside the task’s folder, so the agent can’t commit it by accident. macOS clears it after about three days without use: ask the agent to copy what it must keep.
- **What the agent gets:** the files’ paths, with your words. Claude Code attaches the images to its prompt. Codex and Antigravity open the files. Grok has no thread on the iPhone.

If you tap a notification while the camera is open, its thread opens once your photo is attached or you cancel. If a photo can’t go, the app says why and keeps your words and the photo. A server from before protocol 7 takes no images: the menu asks you to update it. If you turned the camera off for Nirux, allow it in **Settings › Apps › Nirux**.

### Stop a turn from your iPhone

The **Stop** button appears above the message field when your Mac offers to interrupt the current turn. Both Nirux on your Mac and your Nirux Cloud server must support this feature. **Stop** is unavailable while a question or permission request awaits your answer.

Tap **Stop** in the thread, or touch and hold the agent on the home screen and choose **Stop**. Your Mac sends at most one Stop per turn, even if two phones ask. A late request can’t stop the next turn.

**Stop requested…** changes to **Stopped** only when the agent confirms. A message you already sent may start a new turn right away. **Not stopped** explains why the request failed. If you see **Stop unconfirmed**, check the session on your Mac.

A session on a machine of the server has **Stop** in the thread’s menu. If its machine advertises `machineStopV1`, you can write to the session again afterwards. Otherwise it takes no more messages: the message field closes and the thread says so. A session that began on your Mac comes back there with Resume Here. The field is also closed while a session goes back to your Mac.

### Limits on answer delivery

- The journal follows the Claude process that asked the question. If a second Claude finishes a turn in the same terminal, bring the original Claude back with `fg` and click **Paste it**. If Nirux can’t confirm the original process, turn or terminal reader, the row says what it is waiting for. Close an editor or finish an open dialog before pasting. If the returning Claude reports an idle prompt after another Claude’s Stop, the row says “Waiting to confirm Claude’s turn” until the original Claude reports its next Stop.
- Before a paste, Nirux saves the answer number and rechecks the terminal. It marks the answer given once the terminal accepts the entire paste. If the write stops partway or Nirux quits after saving the number, the row says **Answer from Nirux Cloud may be partly pasted · Paste again** when the original question is still open. While Nirux is waiting to read the answer back, the row says **Answer from Nirux Cloud may be partly pasted · waiting for Nirux Cloud**. A permission dialog keeps the question open. Check the original prompt and remove any unwanted text before choosing to paste the whole answer again. Press Enter yourself.
- An automatic answer also leaves Enter to you if the prompt or terminal changes during the paste, or the terminal’s input queue is full when the paste finishes. A foreground process-group change interrupts the writer. Nirux checks readers immediately before writing, but the terminal cannot reserve the input for one reader throughout a paste.

## The server's page

**Open Nirux Cloud**, in Settings › Nirux Cloud, in the command palette (`Cmd+P`) or over a task online, shows the server's page in a browser column of the current task. You sign in there through Cloudflare Access, as in any browser.

## Send Online and Resume Here

Once a server is set, a task whose worker is Claude Code offers **Send Online…** in its row's menu (right-click its row, or **⋯**) and in the command palette (**Send Task Online…**). The task then runs on the server, and you can close your Mac. **Resume Here** brings it back. Only one copy of a task runs at a time: Claude stops here before the server takes the task, and starts here again only after the server gives the conversation back.

Send Online first checks that the server answers. It then measures what it would send, as it would send it; meanwhile the task's row says "Not sent yet", and nothing changes on Nirux Cloud's page or on your iPhone. It asks before anything leaves your Mac, naming what goes where:

- **Code, for a task in a repository:** the task's folder with a `.git` made for the trip: the branch, as much of its history as fits (all of it, else its newest 100 commits, else its last one), and every change git doesn't ignore, left uncommitted as here. It goes straight to the server: no GitHub token, push or origin is needed, and a repository without a remote goes too. This checkout's `.git` doesn't go: no local config, credentials, hooks or other branches. Only origin's address, without credentials, and your git name and email go along, so that commits made online are yours. What git ignores (`.env`, build output, credentials) stays here.
- **Files, for a task without a repository:** the task's folder, as an archive. What a `.gitignore` in the folder leaves out (and your own git excludes) stays on the Mac, as for a repository.
- **Conversation:** the Claude conversation, and Claude's memory notes for the project.

Claude must be waiting at its prompt with nothing typed, and no message from Nirux Cloud waiting for it, otherwise Send Online says so and does nothing. Nirux checks this again after your yes. For repository tasks, commit or unstage staged changes before sending.

The server takes an archive of at most 24 MB (32 MiB in base64), and Cloudflare at most 100 MB in one request (Free and Pro plans): Nirux keeps the whole request under 90 MB. Past either limit, Send Online refuses before anything leaves your Mac and says the size and the limit. A repository too large for the server can go through origin instead, only once you choose it in a second question that names the destination and what is pushed: the commits not on origin yet, plus every change git doesn't ignore as one more commit, on a hidden branch `nirux/online/<task>`. Anyone who can read that repository can read this branch, workflows that run on any push start for it, and the server needs a GitHub token for a private repository (`NIRUX_GIT_TOKEN`). Nirux deletes the branch once the task is back.

### Where the task stands

While the server holds the task, its row says so before anything else, with a **Resume Here** button at its right: "On Nirux Cloud", and what its Claude does there (working, needs you, idle, stopped), read from the server every 30 seconds. Its terminal is covered with the same, and Resume Here and Open Nirux Cloud: typing there would start a second copy. While a task moves, the row and the terminal say the step: packing, stopping Claude here, sending, asking for it back, what the server's Claude does meanwhile, bringing back the files, restarting Claude.

On servers advertising `liveMac`, a status change, a handoff or a new wait also triggers a refresh over the existing HTTP API. The Mac listens on one read-only WebSocket per server for up to 16 tasks sent online. It uses its own Access service token over WSS, refuses redirects and picks up after the last journal entry read. Regular checks continue in the foreground and background, including for older servers and tasks beyond the limit. Removing the service token ends the subscription on the next check.

When its Claude asks for a tool or ends a turn there, Nirux shows a banner while it is in the background, as for a task here: "claude on <server> needs permission" or "finished its turn", and the task's name, never what Claude said. With Settings › Notifications › **Alert only when Claude asks something**, Sonnet first reads the turn's last message from the server, as for a task here: a turn that needs nothing stays quiet, and one it can't read alerts. Nirux reads the task's journal on the server for this, with the row's status: a wait answered from another screen before that reading gives none, and neither does one already open when Nirux starts.

If a move fails, the row and the terminal say why, and offer what is safe now:

- **Retry**: the task is still on the server. Retrying checks where it is before it moves anything.
- **Recheck**: the server may have taken the task, but hasn't confirmed it, so Claude stays stopped here.
- **Restart Claude**: the files and the conversation are here, or the send was refused; Claude starts in the terminal that sent it.

Resume Here waits while the server's Claude ends its turn, up to 10 minutes. It stops waiting sooner and says why when the server's status stays put: still idle after 2 minutes (its runner may not be running), waiting for an answer (answer it in the server's page), or stopped without handing the task back after 5 minutes (the server may have refused the hand-back). With a server that gives no status, it says after 10 minutes that where the task stands is unknown. Asking again is always safe.

If the server tries to give the task back and can't, Resume Here stops waiting and shows the server's reason on the row, with **Retry**. The task goes on there, and its thread on the iPhone shows the reason too. An older server gives no reason: the limits above apply.

### Coming back

Resume Here asks the server for the task back, waits while its Claude stops there, checks the returned session and prepares its files. Git reads the `.git` the server sends only as objects to copy, after its own checks, and its HEAD: none of its config, hooks or other files run or reach your repository. The commits made online land on your branch; what wasn't committed online comes back uncommitted, untracked files untracked. If history was rewritten online, your branch stays where it was, the files still come back, and the online commits stay under `refs/nirux/cloud/returned/<session>`. Memory notes come back only where they changed online. If a note also changed here meanwhile, yours stays, and the server's copy is written beside it with `.from-nirux-cloud` added to its name.

If the branch, index or worktree changed here while the task was online, Nirux leaves them alone and says so: put your changes aside and switch back to the original branch before trying again. Until the task is back, a ref keeps the snapshot that went (`refs/nirux/cloud/sent/<session>`). If Nirux quits or a return is interrupted, the row says so, and Resume Here finishes from where it stopped. Files included in the snapshot and deleted online are removed here too.

## Server

The direct transfer needs a nirux-cloud server that keeps a folder task's archive across hand-overs (nirux-cloud de8d460, #13, or later). Its runner unpacks the folder as it came and packs the whole folder back, `.git` included. From nirux-cloud b70ed38 on, it leaves out what git ignores, and a hand-back that fails is written in the task's journal with its reason (`handover.failed`).

Before raising the archive limit, measure the encoded request and answer sizes against Cloudflare's 100 MB.

## Disconnect

**Disconnect…** deletes the token from the Keychain and forgets the address. While tasks are online on that server, it refuses: bring them back first. A task online can't be closed either. Copies of your sessions stay on the server: turn them off first to have them removed. To connect again, you need the token's secret, or a new token.
