# Agreements

> **Design record:** first step built on 2026-12-28.\
> **Differs today:** nothing known.\
> **User guide:** [Pull requests](../pull-requests.md#what-you-agreed-to).

Agents merge pull requests for the user. For each merge, Nirux writes down which agreement of the user's it found, or that there was none, and lists them. It observes only: it blocks nothing, approves nothing and asks nothing. This step covers merges. Task starts and cleanups come next, then asking and refusing.

The states are modeled in `Specs/Agreements/`. Each `_Buggy` config there shows what breaks without one of the rules below.

## What is written down

`<state dir>/projects/<space id>/agreements.jsonl`: 0600, kept 90 days, 16 MB at most, deleted with the space. It never leaves the Mac.

- **A note** for each message the user sends an agent: when, to which agent, and whether it is a yes, a no or something else. It is written before the Enter reaches the agent, which could merge at once. The words are kept only for a recognised yes or no.
- **An intent** for each merge the queue is about to ask GitHub for, written before the call.
- **A verdict** for each merge, once.

A message counts however it is sent: typed, pasted, clicked in Nirux, answered from the iPhone, or sent from Remote Control. One Nirux types is not the user's.

## What counts as a yes

All of these:

- the user typed all of it key by key, or clicked it. Pasted or dictated text only says the user wrote something;
- it is a yes and nothing else ("ok go", "oui vas-y"). "Yes after the tests" is not one;
- it answers a yes or no question of Claude's that names the pull requests to merge ("Shall I merge #12 and #13?").

Start in the merge queue's sheet is a yes to each pull request it lists. A start by the Lead is not.

A yes counts for the head on screen when the question was asked: the last one pushed from this Mac or read on GitHub by then. When Nirux can't tell which it was, the yes counts as a message.

"Stop" or "don't merge" needs no question when it goes to the Lead or to the agent of the pull request's own task. A plain "no" does: it may answer something Nirux didn't see.

## The verdict

Only messages between the opening of the pull request and its merge are looked at. What was said before it was opened was about something else, or a general go, which rules will cover later.

| Verdict | When | The list says |
| --- | --- | --- |
| agreed | a yes for this version | You agreed 14:02 |
| changed | the yes was for another version | Changed since your yes at 14:02 |
| unclear | the user wrote something else, in any space, or a message may be missing | You wrote to the Lead at 14:02 |
| refused | the last answer is a no | You said no at 14:02 |
| reused | the only yes was for another merge | Your yes at 14:02 was for another merge |
| none | no agent got a word from the user | No agreement found |

"None" is an accusation, so doubt never ends there. The queue's own branch updates keep the version.

## When a note can't be written

Typing never waits for the disk: an Enter goes on after 100 ms at most. The note stays in memory, counts like any other, and is tried again every 10 seconds. A line cut short, or a file that can't be read, makes the merges of that time unclear.

One case is left open (`Agreements_Buggy_UnwrittenCrash`): the disk refuses a note and Nirux crashes before the next try. That message is lost, and a merge after it can read "none".

## Reading the merges

Nirux reads GitHub when the list opens, not in the background. GitHub can list a merge late, so each read starts a day before the last complete one, and a pull request is judged once, by its number. The queue's trains are left out, since their pull requests are listed one by one. So are the merges of other GitHub accounts, and those made before Nirux began to note messages.

A merge the user makes themselves, on GitHub or with `gh`, looks like an agent's: they share the account.
