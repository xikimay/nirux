------------------------------ MODULE QueueFile ------------------------------
\* Models: Sources/Nirux/Util/QueueFile.swift
\* Models: Sources/Nirux/Model/MissionEventCenter.swift
\* Models: Sources/Nirux/Model/AgentHookCenter.swift
\*
\* Writers append one line each (QueueFile.append); one reader drains the
\* queue (QueueFile.Reader.drain): a file a stopped run left aside first,
\* then the queue, taken aside. MissionEventCenter applies a file's lines,
\* then deletes it; AgentHookCenter deletes it, then applies its lines. The
\* reader's app can crash or be killed at any step and come back (Relaunch;
\* a quit waits for the drain). A file that can't be read or deleted (kept
\* for the next drain) isn't modeled. Nor is what a line does once applied: a
\* squad's turn ends quietly, with no status line, after the same drain.
\*
\* A file is an inode. open binds a descriptor to the inode bearing the
\* queue's name and creates one when the name is free (O_CREAT); a line is
\* one O_APPEND write. flock locks the inode; close, or the process's end,
\* unlocks it. An open inode is never freed, so inode ids are never reused
\* under a descriptor (isNamed compares them). Only the reader renames or
\* deletes, so the name can't change between its isNamed and rename: one
\* step. Reading then deleting the taken file is one step: a write between
\* the two lands in a file already read either way. A file system without
\* flock (ENOTSUP) writes and takes unlocked: _Buggy_StalledWriter and
\* _Buggy_ForcedTake together.
EXTENDS Naturals, FiniteSets

CONSTANTS
    Writers,       \* one line each, named after its writer
    MaxOpens,      \* QueueFile.maxOpens: past it, append returns EAGAIN
    NameCheck,     \* append checks isNamed before writing
    WriterTimeout, \* a writer waiting on a held lock writes unlocked (50 ms)
    ReaderForce,   \* the reader takes a held queue unlocked (20 busy drains)
    ReadsLeftover,     \* the drain reads a file left aside before taking the next
    DeleteBeforeApply, \* a file is deleted before its lines apply (hooks)
    CrashBeforeApply,  \* a relaunch between that delete and the apply
    MaxRelaunches

Reader == "reader"
None == "none"
NoInode == 0
Inodes == 1..(Cardinality(Writers) * MaxOpens)
Procs == Writers \cup {Reader}

VARIABLES
    name,       \* the inode bearing the queue's name, or NoInode
    aside,      \* the inode bearing the aside name, or NoInode
    fresh,      \* the next inode O_CREAT makes
    content,    \* the lines in each inode
    holder,     \* who holds each inode's flock
    pc,         \* each process's step
    fd,         \* each process's descriptor
    opens,      \* how many times each writer opened the queue
    reported,   \* the writers whose append returned nil
    delivered,  \* the lines the reader applied
    buffer,     \* lines read from deleted files, not applied yet
    relaunches

vars == <<name, aside, fresh, content, holder, pc, fd, opens, reported, delivered, buffer, relaunches>>

TypeOK ==
    /\ name \in Inodes \cup {NoInode}
    /\ aside \in Inodes \cup {NoInode}
    /\ fresh \in 1..(Cardinality(Inodes) + 1)
    /\ content \in [Inodes -> SUBSET Writers]
    /\ holder \in [Inodes -> Procs \cup {None}]
    /\ pc \in [Procs -> {"open", "lock", "check", "write", "close", "done", "failed", "idle", "take", "read", "delete"}]
    /\ fd \in [Procs -> Inodes \cup {NoInode}]
    /\ opens \in [Writers -> 0..MaxOpens]
    /\ reported \subseteq Writers
    /\ delivered \subseteq Writers
    /\ buffer \subseteq Writers
    /\ relaunches \in 0..MaxRelaunches

Init ==
    /\ name = NoInode
    /\ aside = NoInode
    /\ fresh = 1
    /\ content = [i \in Inodes |-> {}]
    /\ holder = [i \in Inodes |-> None]
    /\ pc = [p \in Procs |-> IF p = Reader THEN "idle" ELSE "open"]
    /\ fd = [p \in Procs |-> NoInode]
    /\ opens = [w \in Writers |-> 0]
    /\ reported = {}
    /\ delivered = {}
    /\ buffer = {}
    /\ relaunches = 0

Unlock(p) ==
    holder' = IF fd[p] # NoInode /\ holder[fd[p]] = p THEN [holder EXCEPT ![fd[p]] = None] ELSE holder

-----------------------------------------------------------------------------
\* QueueFile.append

WOpen(w) ==
    /\ pc[w] = "open"
    /\ IF opens[w] = MaxOpens
       THEN /\ pc' = [pc EXCEPT ![w] = "failed"]
            /\ UNCHANGED <<name, fresh, fd, opens>>
       ELSE /\ IF name = NoInode
               THEN /\ name' = fresh
                    /\ fresh' = fresh + 1
                    /\ fd' = [fd EXCEPT ![w] = fresh]
               ELSE /\ fd' = [fd EXCEPT ![w] = name]
                    /\ UNCHANGED <<name, fresh>>
            /\ opens' = [opens EXCEPT ![w] = @ + 1]
            /\ pc' = [pc EXCEPT ![w] = "lock"]
    /\ UNCHANGED <<aside, content, holder, reported, delivered, buffer, relaunches>>

WLock(w) ==
    /\ pc[w] = "lock"
    /\ \/ /\ holder[fd[w]] = None
          /\ holder' = [holder EXCEPT ![fd[w]] = w]
       \/ /\ WriterTimeout
          /\ holder[fd[w]] # None
          /\ UNCHANGED holder
    /\ pc' = [pc EXCEPT ![w] = "check"]
    /\ UNCHANGED <<name, aside, fresh, content, fd, opens, reported, delivered, buffer, relaunches>>

\* Moved aside since it was opened: close, open the next file.
WCheck(w) ==
    /\ pc[w] = "check"
    /\ IF NameCheck /\ name # fd[w]
       THEN /\ Unlock(w)
            /\ fd' = [fd EXCEPT ![w] = NoInode]
            /\ pc' = [pc EXCEPT ![w] = "open"]
       ELSE /\ pc' = [pc EXCEPT ![w] = "write"]
            /\ UNCHANGED <<holder, fd>>
    /\ UNCHANGED <<name, aside, fresh, content, opens, reported, delivered, buffer, relaunches>>

WWrite(w) ==
    /\ pc[w] = "write"
    /\ content' = [content EXCEPT ![fd[w]] = @ \cup {w}]
    /\ reported' = reported \cup {w}
    /\ pc' = [pc EXCEPT ![w] = "close"]
    /\ UNCHANGED <<name, aside, fresh, holder, fd, opens, delivered, buffer, relaunches>>

WClose(w) ==
    /\ pc[w] = "close"
    /\ Unlock(w)
    /\ fd' = [fd EXCEPT ![w] = NoInode]
    /\ pc' = [pc EXCEPT ![w] = "done"]
    /\ UNCHANGED <<name, aside, fresh, content, opens, reported, delivered, buffer, relaunches>>

Writer(w) == WOpen(w) \/ WLock(w) \/ WCheck(w) \/ WWrite(w) \/ WClose(w)

-----------------------------------------------------------------------------
\* The drain: a file left aside, QueueFile.Reader.takeAside, read and delete

RLeftover ==
    /\ pc[Reader] = "idle"
    /\ ReadsLeftover
    /\ aside # NoInode
    /\ pc' = [pc EXCEPT ![Reader] = "read"]
    /\ UNCHANGED <<name, aside, fresh, content, holder, fd, opens, reported, delivered, buffer, relaunches>>

ROpen ==
    /\ pc[Reader] = "idle"
    /\ ~(ReadsLeftover /\ aside # NoInode)
    /\ name # NoInode
    /\ fd' = [fd EXCEPT ![Reader] = name]
    /\ pc' = [pc EXCEPT ![Reader] = "lock"]
    /\ UNCHANGED <<name, aside, fresh, content, holder, opens, reported, delivered, buffer, relaunches>>

\* Locked; busy (close, drain again later); or forced.
RLock ==
    /\ pc[Reader] = "lock"
    /\ \/ /\ holder[fd[Reader]] = None
          /\ holder' = [holder EXCEPT ![fd[Reader]] = Reader]
          /\ pc' = [pc EXCEPT ![Reader] = "take"]
          /\ UNCHANGED fd
       \/ /\ holder[fd[Reader]] # None
          /\ pc' = [pc EXCEPT ![Reader] = "idle"]
          /\ fd' = [fd EXCEPT ![Reader] = NoInode]
          /\ UNCHANGED holder
       \/ /\ ReaderForce
          /\ holder[fd[Reader]] # None
          /\ pc' = [pc EXCEPT ![Reader] = "take"]
          /\ UNCHANGED <<holder, fd>>
    /\ UNCHANGED <<name, aside, fresh, content, opens, reported, delivered, buffer, relaunches>>

\* isNamed, then rename onto the aside name, replacing any file there; the
\* lock goes with the close.
RTake ==
    /\ pc[Reader] = "take"
    /\ Unlock(Reader)
    /\ IF name = fd[Reader]
       THEN /\ name' = NoInode
            /\ aside' = fd[Reader]
            /\ pc' = [pc EXCEPT ![Reader] = "read"]
       ELSE /\ pc' = [pc EXCEPT ![Reader] = "idle"]
            /\ UNCHANGED <<name, aside>>
    /\ fd' = [fd EXCEPT ![Reader] = NoInode]
    /\ UNCHANGED <<fresh, content, opens, reported, delivered, buffer, relaunches>>

\* MissionEventCenter: the lines apply, then the file goes (RDelete).
\* AgentHookCenter: the file goes, its lines wait in memory (RApply).
RRead ==
    /\ pc[Reader] = "read"
    /\ IF DeleteBeforeApply
       THEN /\ buffer' = buffer \cup content[aside]
            /\ aside' = NoInode
            /\ pc' = [pc EXCEPT ![Reader] = "idle"]
            /\ UNCHANGED delivered
       ELSE /\ delivered' = delivered \cup content[aside]
            /\ pc' = [pc EXCEPT ![Reader] = "delete"]
            /\ UNCHANGED <<aside, buffer>>
    /\ UNCHANGED <<name, fresh, content, holder, fd, opens, reported, relaunches>>

RDelete ==
    /\ pc[Reader] = "delete"
    /\ aside' = NoInode
    /\ pc' = [pc EXCEPT ![Reader] = "idle"]
    /\ UNCHANGED <<name, fresh, content, holder, fd, opens, reported, delivered, buffer, relaunches>>

\* The drain's end: after the file left aside, and the queue taken, if any.
RApply ==
    /\ pc[Reader] = "idle"
    /\ buffer # {}
    /\ delivered' = delivered \cup buffer
    /\ buffer' = {}
    /\ UNCHANGED <<name, aside, fresh, content, holder, pc, fd, opens, reported, relaunches>>

ReaderStep == RLeftover \/ ROpen \/ RLock \/ RTake \/ RRead \/ RDelete \/ RApply

\* The app crashes or is killed and comes back: its descriptor, its lock and
\* the lines it held in memory go; a file it took aside stays.
Relaunch ==
    /\ relaunches < MaxRelaunches
    /\ pc[Reader] # "idle" \/ buffer # {}
    /\ CrashBeforeApply \/ buffer = {}
    /\ Unlock(Reader)
    /\ fd' = [fd EXCEPT ![Reader] = NoInode]
    /\ pc' = [pc EXCEPT ![Reader] = "idle"]
    /\ buffer' = {}
    /\ relaunches' = relaunches + 1
    /\ UNCHANGED <<name, aside, fresh, content, opens, reported, delivered>>

-----------------------------------------------------------------------------

\* Every writer returned and the reader drained the queue.
Finished ==
    /\ \A w \in Writers : pc[w] \in {"done", "failed"}
    /\ pc[Reader] = "idle"
    /\ name = NoInode
    /\ buffer = {}
    /\ UNCHANGED vars

Next == (\E w \in Writers : Writer(w)) \/ ReaderStep \/ Relaunch \/ Finished

Spec == Init /\ [][Next]_vars /\ (\A w \in Writers : WF_vars(Writer(w))) /\ WF_vars(ReaderStep)

\* "A line a writer reports written is in the file the reader takes, or in
\* the next one, never in one already read."
NoLostLine ==
    \A w \in reported :
        \/ w \in delivered
        \/ name # NoInode /\ w \in content[name]
        \/ aside # NoInode /\ w \in content[aside]
        \/ w \in buffer

EveryReportedLineIsRead == \A w \in Writers : [](w \in reported => <>(w \in delivered))
=============================================================================
