# Product tasks

> Not wired yet: this is the model only (`ProductTask`, NiruxCore). The file
> per space, the Lead's tools, the Product column, the task's sheet and Attest
> come next, behind a space setting, off by default.

Status: study approved by the user on 2026-12-15 ("Oui go"). First version in
five pull requests, without Linear: the model, the file per space and the
Lead's tools, the Product column, the sheet, Attest.

With tickets on one side and terminals on the other, the user is the glue:
they copy the brief into a session, report the status by hand, and "merged"
passes for "done". A product task is a promise and what proves it kept. Nirux
already knows what its sessions and pull requests do, so nobody types a
status.

## Decided

- **A product task is a feature of the plan that lasts longer than a day.**
  Same id, same title, same place in the user's order. No second list.
- **Three stations: Brief, Build, Proof.** Where a task stands is read from its
  sessions and pull requests, like a Board row.
- **Merged is not delivered.** Delivery is defined with the brief, by
  criteria. A criterion is a fact Nirux reads (every pull request on main, a
  nightly carries them) or an attestation a person signs: who, when, which
  build, which device, what they saw. An agent never attests.
- **A failed try stays on the task.** "It doesn't" keeps what the user saw; the
  next session starts from it, and the criterion is asked again once a nightly
  carries the fix.
- **A proof speaks for the code it saw.** An attestation older than a merge a
  nightly carries is asked again. New work on a delivered task takes the
  delivery back.
- **A brief without criteria** may start a session and is never delivered.
- **"Yours" is not amber.** Amber keeps one meaning: an agent is stopped.

## The model

`ProductTask` is its journal: `ProductTask.Event`s, added at the end, each
with its time and author (`TaskThread.Author`). Its brief, criteria, sessions,
pull requests and delivery are read from the events in order; no field is set
apart from them. `record` adds a person's, the Lead's or an agent's change;
`settle` adds what Nirux reads in `ProductTask.Evidence` (the open tasks in
the feature, their pull requests, what a nightly carries): a session or a pull
request seen for the first time, a pull request's end, a fact that turned, a
proof the code outran, the delivery once every criterion holds.

Who may change what:

| | Brief, criteria | Take | Note | Attest | Drop, reopen, "after" |
| --- | --- | --- | --- | --- | --- |
| User | writes | yes | yes | yes | yes |
| Lead | proposes | | yes | | |
| A task's agent | | | on its own session | | |
| Nirux | | | yes | | |

Sessions, pull requests, facts and the delivery are Nirux's alone: `record`
refuses them from anyone. A refused change throws a `ProductTask.Refusal` with
its sentence and leaves the task as it was, like `Plan.Refusal`.

## The reading

`reading` gives a task's station, state, phrase and clock from one ladder:
the first rung that fits wins, so the four can't disagree.

1. Dropped.
2. Needs you: one of its agents asks.
3. Failed: a session failed, or a pull request has conflicts or red checks.
4. Working.
5. Failed: a person tried it and it doesn't work.
6. Delivered.
7. Yours: a brief to take, to write, or to give criteria.
8. Waiting: a pull request's checks, its merge, the merge train.
9. Built: waiting for the nightly, then yours to attest.
10. Waiting after another product task; yours to start a planned session;
    ready; no one on it.

## Not yet

- A session moved out of the feature after its pull request was noted still
  counts through that pull request.
- Questions and answers stay in each session's thread (`TaskThread`); the
  sheet will join them at read.
- Linear, as an option: read first, then the status only, one owner per field.
