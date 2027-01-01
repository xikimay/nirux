# Agreements

> **Design record:** first step built on 2026-12-28 for merges, on 2026-12-30 for task starts and cleanups; the card on 2026-12-30; the receipt, typed answers to the card, tasks' proposals on it, the setup card, the mark, the gate before a merge, the rule and “full autonomy” on 2026-12-31; what merged while the user was away on 2027-01-01.\
> **Differs today:** nothing known.\
> **User guide:** [Pull requests](../pull-requests.md#what-you-agreed-to).

Agents merge pull requests, start tasks and clean them up for the user. For each of these acts, Nirux writes down which agreement of the user's it found, or that there was none, and lists them. The list observes only: it blocks nothing and approves nothing. What lets a merge of Nirux's through, or keeps it back, is [the gate](#the-gate). Nirux asks for the merges a Lead or a task proposes, on [a card](#the-card), and says what it understood of the answer on [a receipt](#the-receipt). It asks for [what an agent may not set up alone](#the-setup-card) on a card too. Someone who keeps saying yes can stop being asked for a time, with [a rule](#the-rule), or [until the morning](#until-the-morning), and hears [what merged meanwhile](#while-you-were-away) when they are back.

The states are modeled in `Specs/Agreements/`: `Agreements.tla` for merges, `OwnActs.tla` for what Nirux does itself, `Asks.tla` for the card, `Receipts.tla` for a yes from the word to the merge, and its Undo, `Gate.tla` for the gate, `Rule.tla` for a right that ends and for what offers it, `Recap.tla` for what the user is told once they are back. Each `_Buggy` config there shows what breaks without one of the rules below.

## What is written down

`<state dir>/projects/<space id>/agreements.jsonl`: 0600, kept 90 days, 16 MB at most, deleted with the space. It never leaves the Mac.

- **A note** for each message the user sends an agent: when, to which agent, and whether it is a yes, a no or something else. It is written before the Enter reaches the agent, which could merge at once. The words are kept only for a recognised yes or no.
- **An intent** for each merge the queue is about to ask GitHub for, written before the call, and again if GitHub refuses it. It says when the pull request's own task queued it, when a setting let it through rather than a yes, and since when the user was away, if they are to be told.
- **What merged**, once the queue sees it, and **what the user was told** of it: the pull requests [the card](#while-you-were-away) named.
- **An act** for each task Nirux starts or cleans up: its title, branch and pull request, who decided it and when, and an id of its own.
- **A verdict** for each merge and each act, once.

A version of Nirux from before a kind of line was noted takes those lines for missing ones: its merges of that time read unclear, never "none".

A message counts however it is sent: typed, pasted, clicked in Nirux, answered from the iPhone, written in a squad's thread, a key that answers a dialog, the prompt a Claude is launched with in a shell, or sent from Remote Control. Those last two are noted once Nirux reads them in the conversation, a few seconds later. One Nirux types is not the user's: when it launched the agent, a first message within 30 seconds is taken for its own.

## What counts as a yes

All of these:

- the user typed all of it key by key on one line, or clicked it. Pasted or dictated text only says the user wrote something;
- it is a yes and nothing else ("ok go", "oui vas-y"). "Yes after the tests" is not one;
- it answers a yes or no question of Claude's that asks to merge pull requests it names ("Shall I merge #12 and #13?"), or to [start or clean up tasks it names](#task-starts-and-cleanups). Only wordings known to ask just that count: "Shall I merge #12 once CI is green?" is not one, nor anything in parentheses. Nirux reads the question the message ends on, with or without the setting that tells a question from a report: a condition on another line or in an earlier sentence isn't seen.

Merge on [the card](#the-card) is a yes to each pull request ticked, and Not Now a no to each one shown. Start in the merge queue's sheet, and Resume on the Board, are a yes to each pull request of the queue, and the user's Stop a no to those not merged yet. The Lead's are neither, nor is a pull request [queued by its own task](project-board.md#312-a-task-queues-its-own-pull-request), even where the user lets tasks do so: that is a setting, not a word on this merge. The list says so instead of a verdict of doubt, and "queued by its task" beside it; the verdict in the log stays the same.

A yes counts for the head on screen when the question was asked: the last one pushed from this Mac or read on GitHub by then. When Nirux learned of another one since, it can't tell which it was, and the yes counts as a message.

"Don't merge" is a no whatever was asked, and "stop" when nothing was, if it goes to the space's Lead or to the agent of the pull request's own task. A plain "no" needs the question: it may answer something Nirux didn't see.

## The verdict

Only messages between the opening of the pull request and its merge are looked at, the queue's merges included: GitHub can refuse the queue's call, and the user say stop before someone else merges. What was said before it was opened was about something else, or a general go, which rules will cover later.

| Verdict | When | The list says |
| --- | --- | --- |
| agreed | a yes for this version, or for this act | You agreed 14:02 |
| changed | the yes was for another version | Changed since your yes at 14:02 |
| unclear | the user wrote something else, in any space, or a message may be missing | You wrote to the Lead at 14:02 |
| refused | the last answer is a no | You said no at 14:02 |
| reused | the only yes was for another merge or act | Your yes at 14:02 was for something else |
| none | no agent got a word from the user | No agreement found |

A merge [the gate](#the-gate) let through under a setting says "Allowed by your setting" in place of all of these but a yes and a no. One made outside the merge queue without a word of the user's says "Nirux wasn't asked", with a calm mark: it may be the user's own, on GitHub.

When the user wrote again between a yes and the merge, without a yes or a no, the verdict stays and the list says so: "You agreed 14:02, then wrote to the Lead at 14:05". Nirux doesn't know what those words were.

"None" is an accusation, so doubt never ends there. A message within 5 seconds of either time is unclear: GitHub's clock is another. The queue's own branch updates keep the version.

## The card

A Lead calls `queue_merge`, or a task `queue_pull_request`, in a space that keeps the Start for the user. Nirux used to open the merge queue's sheet over their work; it now puts one card in "Waiting for you", and the call returns at once, telling the Lead to end its turn. The user answers when they like: Merge, Not Now, or Review…, which opens the sheet on what they left ticked. The Lead gets the answer as a `[Nirux Mission]` line.

With **Allow Lead to start the merge queue** on: no card, no wait, the sheet where it opened already, and a task's proposal goes to the Lead. With **Allow tasks to queue their own pull request** on, theirs leave by themselves, with no card either. What an open card has when one is turned on [goes too](#what-waits-goes-too). Only what the user said no to is still [asked on the card](#the-gate).

**What it shows.** The words are Nirux's; the Lead gives numbers. Each pull request is a line, with its title, its head, its checks and what the sheet would warn of (no code review yet, a check only a new run can turn green, a workflow file). A train that waits to be resumed, whose place the new queue would take, is named too. Several have a box each, ticked: one the user unticks is a no for that version. Under them, what a yes does: the base, the cadence, the post-merge workflow, and that a dry run merges nothing. All the pull requests can go, or the user isn't asked and the Lead hears which can't, and why.

**One card for a repository's queue**, whoever asked, and one yes makes one train. What a task proposes joins the open card, or opens one, in a train when the repository can take one; its line names the task. It waits until it can go: with a conflict or a red check, Nirux reads it again every 5 minutes, then asks. Another `queue_merge` changes what the Lead asked for, and it hears which pull requests are no longer asked; the tasks' lines stay. What the user had unticked stays unticked, at a new head too. The Lead hears about the whole card, a task about its own pull request only (`TaskAsk.Outcome`).

**Only a click in this run is a yes.** It takes one click on a button that has sat still for 0.6 s, never a key. Closing the panel answers nothing, and no card ends with time. `<state dir>/projects/<space id>/asks.json` (0600, deleted with the space) is written before the card shows, but proves nothing: after a relaunch, Nirux reads GitHub and asks again what waited, and what was agreed to and not used yet. What it can't ask again yet still waits, and the Lead hears why.

**The click runs the preflight again**, and the queue merges the heads the card showed, or nothing:

| Meanwhile | What happens |
| --- | --- |
| nothing changed | the queue starts, and the Lead hears it |
| a push, a new warning, other Board settings (the base, the merge method, the checks, the post-merge workflow) | nothing merges; the card comes back as things are now |
| one of them merged or closed | nothing merges; the yes to the others stands |
| GitHub can't be read, another queue runs, the user prepared another list on the Board | nothing merges; the yes stands |

A yes that stands serves the next `queue_merge` or `queue_pull_request` for the same versions, without a second card, until Nirux quits or the user says no. So does the yes to a merge GitHub refuses. It serves one merge, and [every no](#every-yes-and-no) takes it back.

**While it waits**, a push replaces the card by one for the new head, and pull requests merged or closed leave it. A Start from the sheet answers it: those the user had unticked are a no, and the Lead hears which of the others had no answer. Nirux reads GitHub for it only once the Board or the task's row saw a change, at most once a minute.

**A no is kept 90 days** for that version: the Lead that asks again is told so. A new head may be asked. The same one may too with `ask_again`, when the user brings it up; a task asks them, since its tool takes no argument.

**Where the sheet stays.** When no card can show: Nirux has no window, or `asks.json` can't be written, can't be read, isn't a regular file or comes from a newer Nirux.

**Another subject.** Nothing in `AskStore.swift`, `NiruxShellView+Asks.swift` or `AskLinesView.swift` knows of merges. A caller registers an `AskSubject` (what a click does, what the agent hears, whether the ask still stands) in `asks.subjects`, builds an `AskCard`, opens it with `openAsk` and ends it with `settleAsk`. `NiruxShellView+MergeAsks.swift` is the first one, `NiruxShellView+SetupAsks.swift` the second, `NiruxShellView+MergeRules.swift` the third.

**What only the user can do.** A line with a `button` has no tick. No yes covers it, and its button (`AskSubject.open`) opens where the user does it. The subject sees it done and takes it off the card. A card with only such lines has no yes.

## The setup card

`change_setup` sets at once what gives nothing: a display option, a right taken back. The rest goes on this card: a right, what spends the user's plan, what leaves the Mac.

**The agent names, Nirux writes.** The call gives names and values of `SetupSetting`'s catalogue, and steps (`github`, `iphone`). The titles, what each gives and its warnings are in `SetupAsk.swift`. One name or value that isn't in the catalogue refuses the whole call.

**Ticks.** A line comes ticked when the agent says that the user asked for it, unticked when it says it is its own idea (`proposed`). Nirux can't check which: the user sees each line before the click. A right to merge, a mode where every command runs unasked and **Refuse what can’t be undone** off never come ticked, whoever asked. A CLI's `auto` and `default` modes and Claude Code's sandbox may come ticked, and say under their title which commands can run unasked. What stays unticked under **Allow** is a no, kept 90 days as **Not Now** is.

**One card for a space.** The same agent's next call replaces it, and it hears what is no longer asked. Another agent's call is refused while the first one lives, and takes the card over once it is gone, without the ticks the user had put.

**A no** to what is for all of Nirux (Settings, the two steps) holds in every space, for the next call: a card that waits already stays, and deleting the space where it was said forgets it. **Not Now** is a no to the whole card, its steps included. Their buttons work before the answer.

**The click** sets what is ticked through the functions Settings and Space Settings use, starts the Lead as its menu does, and shows on the agent's row with Undo. The steps left keep a card of their own. What can't be saved is said to the user and to the agent. A setting that does nothing without another one is only asked with it, and only set with it. Once the task that asked is closed, the Lead's row has the card and the Undo.

**While it waits**, Nirux compares it with the settings at each heartbeat. What is set or done leaves the card, and the agent hears it once. GitHub is done when `gh` has an account. The iPhone is one line that goes through what is left, in order (`PhoneStep`): the server, its token, a server that pairs iPhones, the phones' token, the pairing. Each time one is done, the agent hears it with the next. **Not Now** is a no to the rest of the way. The line is done when the server lists a paired phone. With Nirux in front, it reads all this every 30 seconds while the line waits, or every ten minutes once the Keychain or the server has refused its token. An agent's call, `read_setup` included, waits 20 seconds at most for it. In those ten minutes, `read_setup` asks the server again but not the Keychain, unless the user acted on it: a click on the line, a check or a save in Settings. A token the server refuses is a step to do. A server Nirux can't reach is not: `read_setup` says why it couldn't check, `change_setup` doesn't ask for it, and a line that waits already keeps its words. A line that now warns of more loses the tick the user had put. While `defaults.json` can't be read, the card stays as it is and the click sets nothing. After a relaunch the card is worded again from the catalogue, with the ticks it first had but for those the user took off, as a merge's card is: a line written into `asks.json` that isn't in it shows nowhere.

**Where there is no card.** Turning the team off, which closes the Lead and the Board and asks for itself; keeping no conversation, which deletes some; setup scripts, environment variables. The Nirux Cloud server and the tokens are typed in Settings, which the iPhone's line opens: no tool takes one, and no agent sees one, nor the server's address.

## The mark on a right

A space's rights live in `defaults.json`, which Nirux reads again at each use, so any program of the user's could give itself one by writing it. Three of them merge without a click: **Allow Lead to start the merge queue**, **Allow without local code review** and **Allow tasks to queue their own pull request**. They count only when Nirux's own record has them too, and only a click puts one there: in Space Settings, on the setup card, on [a rule's card](#the-rule), or on Undo.

The record is one Keychain item (`com.xikimay.nirux.rights`, this Mac only), read at launch, then only written. The mark stops a file edit, by mistake or on purpose. It isn't a wall against a program that sets out to forge it.

**At an update**, the first launch without a record writes one from what every space's file holds. This trusts the files once: a right an agent had written before then counts. Nothing is asked again, and no right is lost: a file that can't be read at that launch is trusted the first time it can. From then on, a right that shows up in a file doesn't count, and each launch drops from the record those that a file no longer has, and those of a space that is gone. `read_setup` and Space Settings › Lead say so, and the switch there reads off until the user turns it on.

| It protects against | It doesn't |
| --- | --- |
| an agent that writes, restores or copies `defaults.json` | a program that deletes the Keychain item, or puts its own in its place, then waits for a relaunch. macOS asks nobody for that |
| a right set by another Mac's copy of the file, or by an older Nirux run since | one that clicks in Nirux, or changes the app itself |
| the right of a deleted space whose folder comes back | the other settings of the file: modes, budgets, what goes to Nirux Cloud |

When the record can't be read, or the first one written, no right counts until Nirux can: it tries again at the next launch, when Space Settings opens, when one of these switches is turned on, and when something needs a right, every ten minutes at most. One reading at a time: while macOS asks the user, Nirux asks nothing more and records no right. Any other setting changes without it. A right that can't be recorded isn't given, and Nirux says why. One taken back stops counting as soon as the record or the file takes it. When the record refused it, Nirux writes it again once Space Settings opens or a setting changes, before it quits. A copy of Nirux with a state folder of its own (a debug build, a test) keeps the record in a file beside its state, which protects nothing.

## The receipt

After a yes to a merge, the row of the agent that got it reads "You agreed to merge #12", with **Undo**. The words are Nirux's, not the agent's, and nothing else is new: it is one more thing a row offers (`SidebarRowOffer`), after what is urgent there and before what can wait (the Lead's older options, its proposals to review). It shows for a click on the card, a Start in the sheet that answers one, and a yes typed to an agent. It shows for merges only, never for words Nirux didn't recognise, a dry run, or a queue no agent asked for: the Board has that one's Stop.

**Undo lasts as long as it can be kept**, not a number of seconds: until GitHub is asked for that merge, or the pull request is merged or closed. With several pull requests in one yes, the row names those left. A yes GitHub refused can be taken back again. A receipt doesn't survive a relaunch, since no yes does.

**Undo takes back that yes alone.** The pull request leaves the queue, the list and the card. The others go on: a train not merged yet is made again without it, which costs its CI run, and the queue ends when nothing is left. One that holds its commits stops the queue, since GitHub would mark both merged. The log holds the user's no for the versions they had agreed to, the same no as Not Now's, and the agent that got the yes hears it. An agent can always run `gh pr merge` itself: Undo promises only that Nirux's merge queue leaves the pull request out.

### A typed answer

"Shall I merge #12?", "yes": the user has answered, so the card about #12 shouldn't ask again. A yes that [counts](#what-counts-as-a-yes) is followed as the click is, by the same function, with the same preflight. The other lines of the card stay asked. It is all or nothing: nothing changes, and the card stays, when

- Nirux doesn't know the head of one of the pull requests named, or learned of another since the question;
- the card shows another head;
- the card warns of anything, a dry run included: the question said nothing of it.

With no card open, the yes stands: the agent usually calls at once, and nothing is asked again. Said again after a click, it still covers what that card warned of. While a yes is followed, its call is told the merge is under way, and starts no second queue.

A typed no to such a question is Not Now for the pull requests it names, and Undo for the yes they had, short of a merge already asked of GitHub. Like Not Now, it leaves the Board's list alone when that is the user's own, but for what a yes had put on its way. "Stop" names none: it takes back only the yeses nothing has used yet, of the pull requests that agent is about, and a queue that runs keeps its own Stop. "Don't merge" names none either, but it is about merges: it is a no to each open pull request that agent could have merged (to the Lead, all those of the space's repositories, whose lists Nirux reads again then), the queue's included. A toast names them, and says when a list couldn't be read whole while a setting could still merge what it misses. "Stop merging" and "stop the merge queue" are a "stop": they may mean this queue alone. Any other words change nothing.

### Every yes and no

Each one reaches the card, the yeses that stand, the noes kept, the receipt and the log.

| The user | Its effect |
| --- | --- |
| Merge on the card; a typed yes | a yes; the noes kept for these versions are forgotten, and the other lines of the card stay asked |
| Start in the sheet, from the Board or Review… | the same yes. A card about any of them is answered: what was unticked is a no, and the rest isn't asked any more |
| Resume on the Board | a yes to what that queue holds, which leaves the card |
| Not Now; a box unticked, once the card or its sheet is answered; a typed no; Undo | a no kept 90 days: no card asks about these versions again by itself, and [no setting](#the-gate) merges any other |
| Stop (the Board, the status bar, Stop All) | no yes left in that queue; what was still being read merges nothing. No card comes by itself, but the Lead may ask again |
| Remove from Queue, Clear Queue | off the card and the yeses, with no no kept: that is about the list |
| "don't merge", not "stop merging" | a no, as above, to each open pull request its agent could have merged |
| "stop" | the yeses nothing used yet; no no kept |
| the task closed or discarded | what it proposed leaves the card, unless the Lead asked for it too |
| the space deleted | its card, yeses and noes go with it |
| either switch turned on | nothing new is asked, and [what it covers](#what-waits-goes-too) of an open card goes; the rest stays, and still works |

Not a word of the user's, but it counts: a push ends a yes nothing used, and brings the card back with the new head; a queue that has a pull request already takes it off the card; one that stopped by itself brings back what tasks proposed, but for what a yes still stands for, which waits for the Lead's call; merged or closed elsewhere, it leaves everything; a quit ends every yes.

## The gate

Every merge Nirux asks GitHub for goes through one function just before the call, `passMerges`. In one step, it finds what allows each pull request of the call, sees that it still holds, uses it and writes the intent. No word of the user's comes in between, and without it nothing is sent. A train is one call: all its pull requests pass, or nothing is sent.

| What it finds for a pull request | What happens |
| --- | --- |
| a yes to this version that nothing used, no older than the user's last no | it merges, and the yes is used |
| else a no, whatever its version and its space | it leaves the queue as at an Undo; the others go on |
| else a right it was queued under, which still counts | it merges, "Allowed by your setting" |
| none of these | nothing more is sent: the queue stops, and its train stays open to resume |

**Each way into the queue states what it goes by**, in an argument without a default: the user's Start, Resume, click or typed yes by that yes; the Lead's and the tasks' calls by the rights they rest on. A Start of the Lead's with a pull request nobody reviewed rests on two, and both must still count at the merge. Turning a right off stops what goes by it, and nothing else. So does [its end](#the-rule), which the stop names: "ended on January 30 at 3:49 PM".

**A no holds until the user agrees again**: a yes to any version, a Start or a Resume of theirs, or 90 days. A push doesn't get past it, nor does the agent. Under a right, `queue_merge` asks about that pull request on the card and queues the others at once; `ask_again` brings back the card, never the merge. One a task queues goes to the card too.

**Nothing is refused in silence.** The Board says "you said no" or "not allowed", its journal why, a toast names what left, and the Lead or the task whose merge it was hears what to do next.

**A Resume goes on without what the user refused since the stop.** Theirs is a yes to the rest. A quit forgets every yes, so the Lead's Resume goes by its right; where that doesn't cover a pull request the user had started, it is refused at once, not at the merge.

**What GitHub refuses gives its yes back.** An answer that doesn't say whether it merged keeps it used: the queue looks, and never asks twice.

**The log never lets a merge through.** The yeses are in this run's memory, the rights in [Nirux's own record](#the-mark-on-a-right), the noes in `asks.json`. When this space's can't be read, a no may be there: a right lets nothing through until it can, and a yes does. Another space's that can't be read is passed over, and a damaged file is an empty one, as for the card.

**An older Nirux** reads a train stopped by the gate as interrupted. It doesn't resume one that a pull request was taken out of: Nirux saves it as closing, and that version starts a new one.

An agent that runs `gh pr merge` itself doesn't go through the gate. The list shows what it merged.

## The rule

After the third yes in a row to merges, the agent's row offers **Always…**. It opens a card that says what it would allow and until when, and one click there allows it for 30 days. A rule is not a new thing: it is one of the three rights of [the mark](#the-mark-on-a-right), with an end. It has the same switch, the same gate and the same Undo.

**Which right.** The one that would have spared the user those cards: the Lead's in a space that has a Lead, on the Lead's row; the tasks' in one that has none, on the row of the task whose merge was agreed to last.

**Which yeses.** Those that the right would have made needless: Nirux applies the checks of a start without a click to what the card shows, and marks the yes once the queue starts with it. So a card that warned of something, a workflow file or a missing review (unless the Lead may merge without one) doesn't count, nor does a pull request they had said no to before, nor a Start of the user's own on the Board. A yes typed with no card does. A no ends the row, and so do a box unticked, an Undo, a Stop and a pull request taken off the queue's list. Only the yeses of the last 30 days count, once each: after a rule, it takes three new ones. The offer stays a day after the last yes and gives nothing. **Not Now** on its card puts it away for 90 days.

**What the card says is what is given**: that right, until the minute it names, at most. The moment is set when the card opens, not at the click. A right that lasts longer already, or has no end, stays as it is. When the Keychain refuses, nothing is given and the card stays. A relaunch drops an open one, since its offer comes back.

**The end is kept beside the right**, in a field of its own of Nirux's record (`GivenRights`), never in `defaults.json`. A Nirux from before the ends doesn't know that field and loses the right: it can't keep it for good. Undo, a save of the Defaults tab and any other setting carry the end along. Only the user's own switch gives a right for good: turned off, then on again.

**At the end**, nobody has to click. Each merge reads the end itself, so a train queued before it stops at the gate and stays open to resume. What shows follows from a deadline (`atWallTime`), and at the next launch when Nirux was closed: the switch goes off, the file loses the right, and Space Settings › Lead says until when it was on, for a week. The record keeps the end, so the first yes after it offers **Always…** again, unless a no came in between.

**A shorter end the Keychain refuses** takes the right out at once, and out of the file: the Keychain still has the later end, which would hold again at the next launch.

**What You Agreed To…** starts with what is allowed now in the space, until when, and how many merges it let through since when, as far as the log goes back, once GitHub was read whole. It says so of a right without an end too. The row opens the switch.

To open such a card with other rights or another end: `NiruxShellView.openRule(_:sparing:by:inSpace:)` with a `MergeRule`.

### Until the morning

“Full autonomy”, typed to an agent, opens a card already filled in: the right above until 9:00, ticked, and in a space with a Lead, **Allow without local code review**, unticked, where it is off. The words give nothing, the click does. It is the rule's card, opened another way (`MergeRule.Way`), with the same record, switch and Undo. A space has one card for both: the one that opens takes the other's place. A **Not Now** to one puts off neither the other nor the words, whose card opens each time.

**Which words.** Only a message the user typed whole, key by key, on one line: not one pasted, dictated, clicked, sent from the iPhone or by a Lead, nor one of Nirux's. `AutonomyPhrases` looks in each part of a sentence for a word for “full” next to one for “autonomy”, each in English, French, Spanish, German, Italian or Portuguese, in one language or two (“full autonomie”), with up to two typing mistakes in the second and one in the first. What stands around them doesn’t count: “finish it, then you do it all in full autonomy” opens the card as “full autonomy” does. Since the card gives nothing, one too many costs a click and one missed a night. “Full automatic” and “total economy” are other words. A question, a quote, a command or a negation of the words opens nothing (“I'm not here tonight” is none), nor does a message that also keeps a merge back (“but leave #12 alone”, “not yet”). It is no yes to what the agent had asked, and the log keeps none of its words.

**Until when.** The next 9:00 at least four hours away, by the Mac's clock and time zone: at 23:30 or 3:00 the coming one, at 7:00 the next day's. The card says the day when it isn't today.

**Where it shows.** On the row of that agent and in "Waiting for you", ahead of what agents ask, without a notification. The list doesn't open by itself, since it would take the keyboard from someone still typing. While the sidebar is folded, a toast says where the card is. Nothing opens in General, with the team off, or where no merge queue is set up.

**On already.** When the queue starts without the user until then at least, a toast says so, once a day for a space, and no card opens. Otherwise the card has only what isn't on for as long, so no click shortens a right. The review's box can only be ticked beside the other: alone, that right does nothing.

**After it.** The agent hears what may merge and until when, and so does the Lead when it is another one. After **Not Now**, it hears that nothing was allowed. The end is a rule's, but for one thing: a night brings **Always…** back after three new yeses, not at the first. Undo puts back what was there, the end of a rule that was over included. A relaunch brings an open card back until its 9:00, with what isn't on then. An end written into `asks.json` can't be later than what the words would give at that moment.

**What the night let through** can be read: in `agreements.jsonl`, the intents let through by a setting (`isBySetting`) between the click and the end. The click is in `asks.json`: the ask of kind `rule` with lines in `@morning`, its answer in `yes`, its time in `endedAt`, and the end it gave in `option`.

#### What waits goes too

Once a right is on, by a card or by its switch, Nirux queues what it covers of the open merge card, with no other click. It does so itself, at its next heartbeat, since the agent that asked may be gone by then. It reads GitHub again, then starts by the same function as the Lead's own `queue_merge`: a new queue, or the train after the one running. Under the tasks' right, what a task proposed takes its usual way to the next train, which leaves ten minutes after the last request; its card stays until then, and a tick taken off meanwhile holds it.

The card keeps a pull request until a queue holds it, so none is lost on the way. A repository has one queue, so an agent that calls `queue_merge` meanwhile merges nothing twice.

These stay on the card, for the user:

- what they unticked, or said no to, a moment before the words included. Neither a relaunch nor the Lead's own `queue_merge` gets past a box they unticked;
- what the card warns of, and what no local code review read while that right is off;
- all of it, while the Board has a list of their own or a train waits to be resumed: a new queue would take its place;
- all of it, after a stop that needs a person (GitHub, a merge or a nightly that failed, a Stop), unless the user gave the right on a card since: the user or the Lead starts the next queue.

What GitHub or the queue refuses is tried again every 5 minutes.

### While you were away

Back after 15 minutes or more, the user finds what merged without asking on the sidebar's card "While you were away", beside the tasks whose turn ended: "3 merged without asking", "#12, #14, #15", then "1 waits for you" and "Full autonomy ended at 9:00" when there is something to say. It shows with the tasks folded, and alone when no turn ended. A press opens **What You Agreed To…**. Another space has a line, which goes there. With nothing merged, the card is as it was.

**The log remembers, not the card.** The stamp "the user was away" is written with the intent, before GitHub is asked, so a quit, a crash or an update loses nothing. Away is what the card already goes by: another app in front, another account, the screen locked or asleep. Only merges a setting let through count, never one the user said yes to.

**Merged, and nothing less.** A call isn't a merge. The queue writes what it sees merged as it had confirmed it, even when GitHub said no to that call: an earlier one took effect. Someone else's merge isn't told: at another head, or that only GitHub's list shows after it refused the queue's call. When Nirux quit before the answer, or the queue stopped without being sure, GitHub is read once the user is back, as the list reads it: a merge it lists counts, and a call it doesn't list eleven minutes later didn't merge. Until GitHub can be read, or for a merge less than a minute old, it waits for the next card.

**Told once.** × writes the pull requests the card named, and no others: one that merges at that moment comes on the next card, and another space, whose line gives only a number, keeps its own card. The press writes them once the list it opens has them: offline, the card stays. A card left alone is back after a relaunch.

**When it comes.** At the first return after a launch too, however short: Nirux can't know how long the user was away before it. Any other return under 15 minutes brings nothing and forgets nothing. What merges while the user is there but was asked for before joins the card.

**"Waits for you"** counts the pull requests on the space's open merge cards, as "Needs you" does, as of now. It doesn't bring the card by itself, nor does a right that ended.

**Off**, in Settings › Notifications, nothing is stamped, and turning it off gives up what wasn't told: nothing piles up for when it is on again. So an agent may turn it on, and only the user's click turns it off.

The logs are read off the main thread, at such a return and when an answer comes after it, never at a refresh of the sidebar.

## Task starts and cleanups

GitHub doesn't list them: Nirux does them, and its log is all there is. They differ from a merge in five ways.

**When it is decided.** A start is the agent's call, or the user's click. A task that waits for another to merge is judged on the call that created it, not on the moment it starts: the yes must come by then, while a "no" that names it counts until Nirux goes ahead. The user's click is a yes to that act alone, whatever the name of the next one, and the list says "You started it yourself".

**What names it.** A start has no id while the question is on screen, so a question names it by its title, in quotes, bold or code, or by its branch: "Shall I start “Dim the lamp”?". Those the agent asked with count too, when Nirux cut the title or the branch was taken. A cleanup can also be named by its pull request. Nirux gives each act an id and matches by it everywhere else: two tasks can have one title. One yes serves one act of each name in its question. The names are those of the space: an answer to another space's agent names no task here.

**From when words count.** An answer to a question that names the act counts however old it is. Any other message may have been about it for a while only:

- a start has nothing before it, so its go always comes earlier. Nirux takes the day before the call: long enough for "do the lamp next" in the morning, short enough for the list to say something. "None" is worded as what Nirux knows: "No word from you in the day before";
- a cleanup counts from the call that started its task: "No word from you since the task began".

When Nirux doesn't know that moment (an old or imported task), or can't tell who decided (a planned session or a product task, which the user may have added or checked themselves, with no message to note), the verdict is unclear, never "none" or "for something else".

**Which questions.** Few wordings, in English and French: start or launch, clean up, remove or delete the worktree, and nothing else around the names. "Shall I start “Dim the lamp” with Codex?" or "Shall I close “Dim the lamp”?" are not among them: closing a row may keep its files. A yes to them reads as a message. `AgreementPhrases` has the list, and each wording a test.

A yes clicked on a question longer than 200 characters reads as a message too: Nirux shows that question cut.

**An old no.** A no that names the task counts however old it is, until the user says yes to it. When it is older than the window above and the user has written since, the verdict is unclear: "not yet", then days later "ok, do the lamp now".

**A stop.** "Stop" after a yes makes a start or a cleanup unclear, not refused: nothing says it was about this task. "Don't merge" is about a merge, whatever was asked: it takes back no yes to a task, and a no to a question about a task refuses no merge.

A start is written just before its workspace opens, once its worktree or folder is made. A cleanup is written before git runs, off the main thread, and again when it ends. One that failed isn't listed, even when git had removed part of the folder. One that Nirux quit during is listed as "Cleanup of “Dim the lamp”", with "Nirux quit during it".

### Every path

| Starts | Decided by |
| --- | --- |
| `Cmd+N`, a sub-task, an agent's proposal, a planned session or a product task started from the sheet; New Squad…; a first task; a paired iPhone | the user's click |
| `start_task` and `create_squad`, by a Lead or a task's agent | the call |
| `start_task` for a planned session or a product task | the call; never "none" |
| a waiting task, started by itself or by `set_task_after` | the call that queued it, or that call |
| a waiting task's Start Now | the user's click |
| a planned session a checked line releases | the line, when it was written; never "none" |
| `nirux://new-worktree`, the nirux-worktree skill's | the agent's call; from outside Nirux, the user's click that let it in |

| Cleanups | Decided by |
| --- | --- |
| `close_task`, for a merged worktree or a task's own folder | the call |
| Clean Up Worktree…, "merged · Clean up", the Board's Clean Up… | the user's click |
| Clean Up Merged Worktrees…, one act for each | the user's click |
| Discard Task… | the user's click |

Left out, since nothing is started or no task's files go: Existing Branch…, `nirux://new-workspace`, an imported or resumed conversation, a new Lead or kept agent, closing a row that keeps its files or whose folder is already gone, Keep in Project…, and the queue's own train branches.

**Outside Nirux.** A worktree added or removed with `git` isn't listed. Nirux reads the worktrees only while the Board or a cleanup panel shows them, and what it reads doesn't say who changed them. Listing these would need a poller.

## When a note can't be written

Typing never waits for the disk: an Enter goes on after 100 ms at most, and so does a start. On an M-series Mac, noting a start takes 0.6 ms (median of 500, 36 ms at worst). The note stays in memory, counts like any other, and is tried again every 10 seconds. A line cut short, a file that is full or can't be read, in any space, a deleted space or a task sent to Nirux Cloud, where the user's words don't pass through this Mac, make the merges, starts and cleanups of that time unclear.

Codex and Antigravity say that they ask, not which keys answer, so any key typed in their dialog may. Nirux notes the first one of each dialog, before the agent has it, and no more for 5 seconds. A longer answer is noted again: a pull request may have opened meanwhile.

One case is left open (`Agreements_Buggy_UnwrittenCrash`): the disk refuses a note and Nirux ends before a try that works. That message is lost, and a merge after it can read "none". So can a merge of the queue's when its repository was renamed before the list first read it: [the card](#while-you-were-away) then goes with ×, not with the press.

## Reading the merges

The list opens with what Nirux knows, starts and cleanups included, then adds the merges. Nirux reads GitHub when the list opens, not in the background. Merges, starts and cleanups are judged together, in the order they happened. A start's or a cleanup's verdict is shown at once but kept only when every merge was read, since one may have taken its yes. A verdict on what is less than a minute old is shown, not kept, too: a message sent from Remote Control may not be noted yet. GitHub can list a merge late, so each read starts a day before the last complete one, and a pull request is judged once, by its number. A read that fails midway judges what it got. The queue's trains are left out, since their pull requests are listed one by one. So are the merges of other GitHub accounts, and those made before Nirux began to note messages.

A merge the user makes themselves, on GitHub or with `gh`, looks like an agent's: they share the account.
