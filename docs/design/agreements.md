# Agreements

> **Design record:** first step built on 2026-12-28.\
> **Differs today:** nothing known.\
> **User guide:** [Pull requests](../pull-requests.md#what-you-agreed-to).

Agents merge pull requests for the user. For each merge, Nirux writes down which agreement of the user's it found, or that there was none, and lists them. It observes only: it blocks nothing, approves nothing and asks nothing. This step covers merges. Task starts and cleanups come next, then asking and refusing.

The states are modeled in `Specs/Agreements/`. Each `_Buggy` config there shows what breaks without one of the rules below.

## What is written down

`<state dir>/projects/<space id>/agreements.jsonl`: 0600, kept 90 days, 16 MB at most, deleted with the space. It never leaves the Mac.

- **A note** for each message the user sends an agent: when, to which agent, and whether it is a yes, a no or something else. It is written before the Enter reaches the agent, which could merge at once. The words are kept only for a recognised yes or no.
- **An intent** for each merge the queue is about to ask GitHub for, written before the call, and again if GitHub refuses it. It says when the pull request's own task queued it.
- **A verdict** for each merge, once.

A message counts however it is sent: typed, pasted, clicked in Nirux, answered from the iPhone, written in a squad's thread, a key that answers a dialog, the prompt a Claude is launched with in a shell, or sent from Remote Control. Those last two are noted once Nirux reads them in the conversation, a few seconds later. One Nirux types is not the user's: when it launched the agent, a first message within 30 seconds is taken for its own.

## What counts as a yes

All of these:

- the user typed all of it key by key on one line, or clicked it. Pasted or dictated text only says the user wrote something;
- it is a yes and nothing else ("ok go", "oui vas-y"). "Yes after the tests" is not one;
- it answers a yes or no question of Claude's that asks to merge pull requests it names ("Shall I merge #12 and #13?"). Only wordings known to ask just that count: "Shall I merge #12 once CI is green?" is not one, nor anything in parentheses. Nirux reads the question the message ends on, with or without the setting that tells a question from a report: a condition on another line or in an earlier sentence isn't seen.

Start in the merge queue's sheet, and Resume on the Board, are a yes to each pull request of the queue, and the user's Stop a no to those not merged yet. The Lead's are neither, nor is a pull request [queued by its own task](project-board.md#312-a-task-queues-its-own-pull-request), even where the user lets tasks do so: that is a setting, not a word on this merge. The list says "queued by its task" beside the verdict, which stays the same.

A yes counts for the head on screen when the question was asked: the last one pushed from this Mac or read on GitHub by then. When Nirux learned of another one since, it can't tell which it was, and the yes counts as a message.

"Don't merge" is a no whatever was asked, and "stop" when nothing was, if it goes to the space's Lead or to the agent of the pull request's own task. A plain "no" needs the question: it may answer something Nirux didn't see.

## The verdict

Only messages between the opening of the pull request and its merge are looked at, the queue's merges included: GitHub can refuse the queue's call, and the user say stop before someone else merges. What was said before it was opened was about something else, or a general go, which rules will cover later.

| Verdict | When | The list says |
| --- | --- | --- |
| agreed | a yes for this version | You agreed 14:02 |
| changed | the yes was for another version | Changed since your yes at 14:02 |
| unclear | the user wrote something else, in any space, or a message may be missing | You wrote to the Lead at 14:02 |
| refused | the last answer is a no | You said no at 14:02 |
| reused | the only yes was for another merge | Your yes at 14:02 was for another merge |
| none | no agent got a word from the user | No agreement found |

When the user wrote again between a yes and the merge, without a yes or a no, the verdict stays and the list says so: "You agreed 14:02, then wrote to the Lead at 14:05". Nirux doesn't know what those words were.

"None" is an accusation, so doubt never ends there. A message within 5 seconds of either time is unclear: GitHub's clock is another. The queue's own branch updates keep the version.

## When a note can't be written

Typing never waits for the disk: an Enter goes on after 100 ms at most. The note stays in memory, counts like any other, and is tried again every 10 seconds. A line cut short, a file that is full or can't be read, in any space, a deleted space or a task sent to Nirux Cloud, where the user's words don't pass through this Mac, make the merges of that time unclear.

One case is left open (`Agreements_Buggy_UnwrittenCrash`): the disk refuses a note and Nirux ends before a try that works. That message is lost, and a merge after it can read "none". So can a merge of the queue's when its repository was renamed before the list first read it.

## Reading the merges

Nirux reads GitHub when the list opens, not in the background. GitHub can list a merge late, so each read starts a day before the last complete one, and a pull request is judged once, by its number. A read that fails midway judges what it got. The queue's trains are left out, since their pull requests are listed one by one. So are the merges of other GitHub accounts, and those made before Nirux began to note messages.

A merge the user makes themselves, on GitHub or with `gh`, looks like an agent's: they share the account.
