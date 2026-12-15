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
  criteria. A criterion is a fact Nirux reads (a pull request of its sessions
  is on main and none is open; a nightly carries all they merged) or an
  attestation a person signs: who, when, which build, which device, what they
  saw. An agent never attests.
- **A failed try stays on the task.** "It doesn't" keeps what the user saw; the
  next session starts from it, and the criterion is asked again once the fix
  is where the task's facts want it.
- **A proof speaks for the code it saw.** An attestation older than a merge is
  asked again once the facts hold. A new session or a new pull request takes a
  delivery back at once; a session that only talks again doesn't.
- **A brief without criteria** may start a session and is never delivered. Nor
  is a brief the Lead proposed and the user didn't take.
- **"Yours" is not amber.** Amber keeps one meaning: an agent is stopped.

## The model

`ProductTask` is its journal: `ProductTask.Event`s, added at the end, each
with its time and author (`TaskThread.Author`). Its brief, criteria, sessions,
pull requests and delivery are read from the events in order; no field is set
apart from them, and a journal starts with the task's creation. `record` adds
a person's, the Lead's or an agent's change. `settle` adds what Nirux reads in
`ProductTask.Evidence` and answers how the task reads then, so a row never
asks the user for something the journal doesn't hold yet: a session, its pull
request, a pull request's new standing, a fact that turned, an attestation the
code outran, new work on a delivered task, the delivery once the task is
proven, its work stopped and its row can say so (no session works, asks or
failed).

Evidence is what the app reads when it looks, and it can be partial:

- A session is open (listed with its state) or closed (named in `closed`). One
  the evidence names neither way is unknown, and nothing is concluded: the
  app names closed every session of the task that is open no more.
- A session's work is over once its pull request merged, or once it closed
  with that pull request closed; with none, once it closed or sent its
  result. Its pull request stays in the journal: a later read that misses it
  changes nothing.
- A pull request is told from the others by its URL: a space has several
  repositories. Merged and carried by a nightly are final; a read that says
  otherwise changes nothing. The app reads each one a session or the journal
  names until a nightly carries it; one of a repository that ships no
  nightly counts as carried once merged.
- Times are this Mac's clock: a merge counts from when Nirux saw it. An
  attestation signed before that is asked again.

Who may change what:

| | Brief, criteria | Take | Note | Attest | Drop, reopen, "after" |
| --- | --- | --- | --- | --- | --- |
| User | writes | yes | yes | yes | yes |
| Lead | proposes, until the user takes | | yes | | |
| A task's agent | | | what its session learned | | |
| Nirux | | | yes | | |

Sessions, pull requests, facts and the delivery are Nirux's alone: `record`
refuses them from anyone. A refused change throws a `ProductTask.Refusal` with
its sentence and leaves the task as it was, like `Plan.Refusal`. The user
takes the Lead's brief by saying so or by writing in it. Reopening brings a
dropped task back with its proofs (its facts kept following the code while
it was dropped), and asks a delivered one's attestations again; it is
refused on a task still in progress, and on a delivered one no person tried,
since what is missing there is a criterion.

A journal line this build wouldn't have written (a later build's change,
means of proof, author or time, or a change that isn't its author's) freezes
the task here: no change, no `settle`, and its row says a newer Nirux keeps
it. A task a later build created is kept the same way. The file is only ever
added to, so that line stays as written.

## The reading

A task's station, state, phrase and clock come from one ladder: the first
rung that fits wins, so the four can't disagree.

1. Kept by a newer Nirux; dropped.
2. Needs you: one of its agents asks.
3. Failed: a session failed, or a pull request has conflicts or red checks.
4. Working.
5. Failed: a person tried it and it doesn't work.
6. Yours: a brief to take, to write, or to give criteria.
7. Waiting: a pull request's checks, its merge, the merge train.
8. Delivered.
9. Built: waiting for the nightly, then yours to attest.
10. Waiting after another product task; yours to start a planned session;
    ready; no one on it.

Rungs 5, 8 and 9 are at Proof; the others at Build, or at Brief until the task
has its brief.

## Not yet

- The file and its version: a later build that changes what a known line
  means has to say so, as the plan's `schemaVersion` does. The model only
  catches a line it can't read.
- The store settles before it records: an agent's note names a session the
  journal already holds.
- A session moved out of the feature after its pull request was noted still
  counts through that pull request.
- Questions and answers stay in each session's thread (`TaskThread`); the
  sheet will join them at read.
- Linear, as an option: read first, then the status only, one owner per field.
