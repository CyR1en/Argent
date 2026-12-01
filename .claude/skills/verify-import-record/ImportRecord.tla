---------------------------- MODULE ImportRecord ----------------------------
(* The import record and the rolls' folders, as Import, Move to Roll, Remove from Roll and Remove
   from Rolls change them, with drives that come and go, saves that lag, and a process that can die
   at any step. What an import's review says of each frame is checked against the folders.

   Every action names the Swift it describes. One action is one step that nothing else can come
   between in the code: a main-actor turn, or a stretch of work during which the guards the code
   itself has keep the others out. *)
EXTENDS FiniteSets, Naturals, TLC

CONSTANTS
    Frames,         \* the raws on the card, each its own fingerprint (name, size, capture time)
    Rolls,          \* folders that can be rolls
    NoRoll,         \* a value that is no roll
    NoFrame,        \* a value that is no frame
    MaxEra,         \* how often one folder may join the library again under a new id
    SameName,       \* TRUE: the frames share one file name and size, as when the camera's counter comes round
    Crashes,        \* TRUE: the app can die at any step, keeping only what is on disk
    OutsideEdits,   \* TRUE: Finder can take a raw out of a roll, or put one in, behind the app
    MaxOps,         \* how many things may be begun in one history; 0 for no limit
    Break           \* "none", or the name of a deliberately wrong variant (verify.sh lists them)

VARIABLES
    folder,     \* [Rolls -> SUBSET Frames]: the raws each folder holds now, one to a file name
    library,    \* SUBSET Rolls: the rolls in the library (BookmarkStore.rolls)
    era,        \* [Rolls -> Nat]: which id the folder's roll has; a roll added again has a new one
    connected,  \* SUBSET Rolls: the folders that can be reached now
    count,      \* [Rolls -> Nat]: LibraryRoll.frameCount
    mem,        \* [Names \X Rolls -> record]: ImportHistoryStore's records, one to a roll and file name
    disk,       \* the same, as ImportHistory.json holds them
    copy,       \* the import's copy under way (RollModel.startCopy to recordImportedFrames)
    op,         \* the frame on its way out of a roll (RollModel.relocate)
    result,     \* the open review's matches (ImportedFrameIndex.findMatches)
    owed,       \* ghost: the <<frame, roll>> pairs the record ought to know, Argent having put them there
    lost,       \* ghost: a crash interrupted an update
    unread,     \* ghost: a copy's frames could not be read back, so they were not recorded
    outside,    \* ghost: Finder changed a roll's folder
    ops         \* ghost: how many things have been begun, against MaxOps

vars == <<folder, library, era, connected, count, mem, disk, copy, op, result, owed, lost, unread, outside, ops>>

Name(f) == IF SameName THEN "n" ELSE f
Names == {Name(f) : f \in Frames}
Slots == Names \X Rolls
NoRec == [st |-> "none", era |-> 0, f |-> NoFrame]
Rec(s, e, f) == [st |-> s, era |-> e, f |-> f]
NoCopy == [phase |-> "none", roll |-> NoRoll, todo |-> {}, landed |-> {}, was |-> FALSE, e |-> 0]
NoOp == [kind |-> "none", f |-> NoFrame, a |-> NoRoll, b |-> NoRoll, phase |-> "none",
         carried |-> NoFrame, marked |-> FALSE, new |-> FALSE, ea |-> 0, eb |-> 0]
NoVerdict == [kind |-> "new", rolls |-> {}]
NoResult == [open |-> FALSE, v |-> [f \in Frames |-> NoVerdict], asked |-> {}]
\* LibraryRoll.frameCount when it is nil: the roll's folder has not been counted.
Unknown == 99

\* A record counts only for the roll it was written for: the roll in the library now, under its id.
Slot(m, n, r, s) == r \in library /\ m[<<n, r>>].st = s /\ m[<<n, r>>].era = era[r]
Has(m, s, f, r) == Slot(m, Name(f), r, s) /\ m[<<Name(f), r>>].f = f
\* What `stat` can tell: a file of the frame's name and size is in the folder. Sizes are taken as equal.
NameIn(f, r) == \E g \in folder[r] : Name(g) = Name(f)
NamesDiffer(S) == \A f, g \in S : Name(f) = Name(g) => f = g
Reachable(r) == r \in library /\ r \in connected
Idle == copy.phase = "none" /\ op.kind = "none" /\ ~result.open
Budget == MaxOps = 0 \/ ops < MaxOps
Begun == IF MaxOps = 0 THEN ops ELSE ops + 1

TypeOK ==
    /\ folder \in [Rolls -> SUBSET Frames] /\ \A r \in Rolls : NamesDiffer(folder[r])
    /\ library \subseteq Rolls /\ connected \subseteq Rolls
    /\ era \in [Rolls -> 0..MaxEra]
    /\ count \in [Rolls -> (0..Cardinality(Frames)) \cup {Unknown}]
    /\ \A p \in Slots : mem[p].st \in {"none", "live", "removed"} /\ disk[p].st \in {"none", "live", "removed"}
    /\ copy.phase \in {"none", "copying", "recording"}
    /\ op.kind \in {"none", "remove", "move"}
    /\ result.open \in BOOLEAN

Init ==
    \* Any library from before the record existed: frames in folders, nothing recorded.
    /\ folder \in [Rolls -> SUBSET Frames] /\ \A r \in Rolls : NamesDiffer(folder[r])
    /\ library \in SUBSET Rolls
    /\ era = [r \in Rolls |-> 0]
    /\ connected = Rolls
    /\ count = [r \in Rolls |-> Cardinality(folder[r])]
    /\ mem = [p \in Slots |-> NoRec] /\ disk = mem
    /\ copy = NoCopy /\ op = NoOp /\ result = NoResult
    /\ owed = {} /\ lost = FALSE /\ unread = FALSE /\ outside = FALSE /\ ops = 0

-----------------------------------------------------------------------------
(* The lookup: RollModel.lookupImportedFrames, ImportedFrameIndex.findMatches. It waits for frames
   on their way and runs only from an idle import, so nothing else writes the record while it
   reads. `asked` is the rolls whose folders it reached: a roll that can be reached but that
   RollModel.unavailableRolls still lists as away is not asked. *)

\* A record whose file of that name and size has gone from a folder that was asked.
Stale(n, r, asked) == r \in asked /\ Slot(mem, n, r, "live") /\ ~NameIn(mem[<<n, r>>].f, r)

\* A roll the record already covers is not listed: its count is the number of its plain records.
Covered(r, asked) ==
    count[r] = Cardinality({n \in Names : Slot(mem, n, r, "live") /\ ~Stale(n, r, asked)})

\* A removed mark whose frame is back in its roll: the file's capture time is read, so it is that frame.
PutBack(f, r, asked) ==
    /\ r \in asked /\ Has(mem, "removed", f, r)
    /\ IF Break = "PutBackByName" THEN NameIn(f, r) ELSE f \in folder[r]

Verdict(f, asked) ==
    LET byRecord == {r \in asked : Has(mem, "live", f, r) /\ (NameIn(f, r) \/ Break = "NoFolderCheck")}
        byScan   == {r \in asked : ~Covered(r, asked) /\ f \in folder[r]}
        checked  == byRecord \cup byScan \cup {r \in asked : PutBack(f, r, asked)}
        trusted  == {r \in library \ asked : Has(mem, "live", f, r)}
        marked   == {r \in Rolls : Has(mem, "removed", f, r)}
    \* The code names one roll of the set (the record made last); the rules hold for every one of them.
    IN  IF checked # {} THEN [kind |-> "inRoll", rolls |-> checked]
        ELSE IF trusted # {} THEN [kind |-> "notConnected", rolls |-> trusted]
        ELSE IF marked # {} THEN [kind |-> "removed", rolls |-> marked]
        ELSE NoVerdict

Lookup(asked) ==
    /\ copy.phase = "none" /\ ~result.open
    /\ (op.kind = "none" \/ Break = "LookupDuringMove")
    /\ asked \subseteq {r \in Rolls : Reachable(r)}
    /\ result' = [open |-> TRUE, v |-> [f \in Frames |-> Verdict(f, asked)], asked |-> asked]
    \* ImportHistoryStore.reconcile: a record whose file has gone is dropped, and a removed mark on
    \* a frame that is back is cleared.
    /\ mem' = [p \in Slots |->
                 LET n == p[1] r == p[2] g == mem[p].f IN
                 IF Break = "NoFolderCheck" THEN mem[p]
                 ELSE IF Stale(n, r, asked) THEN NoRec
                 ELSE IF Slot(mem, n, r, "removed") /\ PutBack(g, r, asked) THEN Rec("live", era[r], g)
                 ELSE mem[p]]
    /\ owed' = owed \cup {q \in Frames \X Rolls : PutBack(q[1], q[2], asked) /\ q[1] \in folder[q[2]]}
    /\ UNCHANGED <<folder, library, era, connected, count, disk, copy, op, lost, unread, outside, ops>>

\* RollModel.closeImport: the review ends with nothing copied.
CloseReview ==
    /\ result.open
    /\ result' = NoResult
    /\ UNCHANGED <<folder, library, era, connected, count, mem, disk, copy, op, owed, lost, unread, outside, ops>>

-----------------------------------------------------------------------------
(* Import's copy: RollModel.startCopy, KeeperCopy, recordImportedFrames (which importCopyFinished
   and importCopyStopped share). *)

\* Two frames to import under one name are not copied (ImportReview.clash).
StartCopy(r, todo) ==
    /\ result.open /\ op.kind = "none" /\ Budget
    /\ todo # {} /\ NamesDiffer(todo) /\ r \in connected
    /\ r \in library \/ era[r] < MaxEra
    /\ copy' = [phase |-> "copying", roll |-> r, todo |-> todo, landed |-> {}, was |-> FALSE, e |-> 0]
    /\ result' = NoResult
    /\ ops' = Begun
    /\ UNCHANGED <<folder, library, era, connected, count, mem, disk, op, owed, lost, unread, outside>>

\* KeeperCopy puts one raw in the folder, or finds it there already. A different raw under its name
\* stops the copy, so that raw never lands.
CopyOne(f) ==
    /\ copy.phase = "copying" /\ f \in copy.todo \ copy.landed /\ copy.roll \in connected
    /\ f \in folder[copy.roll] \/ ~NameIn(f, copy.roll)
    /\ folder' = [folder EXCEPT ![copy.roll] = @ \cup {f}]
    /\ copy' = [copy EXCEPT !.landed = @ \cup {f}]
    /\ UNCHANGED <<library, era, connected, count, mem, disk, op, result, owed, lost, unread, outside, ops>>

\* The copy is over, finished or stopped. With frames landed, recordImportedFrames begins: it notes
\* whether the folder is a roll already, and from here no frame leaves a roll (isRecordingImport).
CopyStops ==
    /\ copy.phase = "copying"
    /\ copy' = IF copy.landed = {} THEN NoCopy
               ELSE [copy EXCEPT !.phase = "recording", !.was = copy.roll \in library, !.e = era[copy.roll]]
    /\ UNCHANGED <<folder, library, era, connected, count, mem, disk, op, result, owed, lost, unread, outside, ops>>

\* Once frames on their way have arrived, the copies in the folder are read and, in one main-actor
\* turn, the folder joins the library (BookmarkStore.addRoll), the frames whose copy was read are
\* recorded and the roll is counted. A roll forgotten meanwhile is left forgotten. A folder that
\* cannot be read gives no record, and a roll's count is then no longer known.
CopyRecords ==
    /\ copy.phase = "recording" /\ op.kind = "none"
    /\ LET r == copy.roll
           read == IF Break = "RecordFromCard" THEN copy.todo
                   ELSE IF r \in connected THEN copy.landed \cap folder[r] ELSE {}
           gone == copy.was /\ (r \notin library \/ era[r] # copy.e)
           joins == r \notin library
           eras == IF joins THEN [era EXCEPT ![r] = @ + 1] ELSE era
       IN
       IF read = {} \/ gone
       THEN /\ count' = IF read = {} /\ copy.was /\ ~gone /\ Break # "CountKeptWhenCopyUnread"
                        THEN [count EXCEPT ![r] = Unknown] ELSE count
            /\ unread' = (unread \/ read = {})
            /\ UNCHANGED <<library, era, mem, owed>>
       ELSE /\ joins => era[r] < MaxEra
            /\ library' = library \cup {r} /\ era' = eras
            /\ mem' = [p \in Slots |->
                         IF p[2] = r /\ \E f \in read : Name(f) = p[1]
                         THEN Rec("live", eras[r], CHOOSE f \in read : Name(f) = p[1])
                         ELSE mem[p]]
            /\ count' = [count EXCEPT ![r] = Cardinality(folder[r])]
            /\ owed' = owed \cup {<<f, r>> : f \in read \cap folder[r]}
            /\ UNCHANGED unread
    /\ copy' = NoCopy
    /\ UNCHANGED <<folder, connected, disk, op, result, lost, outside, ops>>

-----------------------------------------------------------------------------
(* Frames that leave a roll: RollModel.removeFromRoll, move, relocate. The open roll is in the
   library and reached. No frame leaves while an import is read, reviewed or recorded
   (RollModel.canChangeFrames). *)

CanChangeFrames == op.kind = "none" /\ ~result.open /\ copy.phase # "recording"
Flushed(m) == IF Break = "NoFlushBeforeFiles" THEN disk ELSE m

\* Remove from Roll, before the raw goes: the record of its name is marked and the record saved
\* (ImportHistoryStore.markRemoved, flush). A crash between the two is a crash before both.
RemoveBegins(f, r) ==
    /\ CanChangeFrames /\ Budget /\ Reachable(r) /\ f \in folder[r]
    /\ LET n == Name(f)
           wasPlain == Slot(mem, n, r, "live")
           marked == IF wasPlain /\ Break # "MarkAfterTrash" THEN [mem EXCEPT ![<<n, r>>].st = "removed"] ELSE mem
       IN
       /\ op' = [kind |-> "remove", f |-> f, a |-> r, b |-> r, phase |-> "saved", carried |-> NoFrame,
                 marked |-> wasPlain, new |-> FALSE, ea |-> era[r], eb |-> era[r]]
       /\ mem' = marked /\ disk' = Flushed(marked)
    /\ ops' = Begun
    /\ UNCHANGED <<folder, library, era, connected, count, copy, result, owed, lost, unread, outside>>

\* Move to Roll, before the raw goes: the record of its name is taken out of the roll it leaves and
\* the record saved (ImportHistoryStore.takeFrames, flush). A plain record is carried; a mark from
\* an earlier removal is taken and dropped. A new roll's folder is not there yet.
MoveBegins(f, a, b) ==
    /\ CanChangeFrames /\ Budget /\ Reachable(a) /\ f \in folder[a] /\ a # b /\ b \in connected
    /\ b \in library \/ (folder[b] = {} /\ era[b] < MaxEra)
    /\ LET n == Name(f)
           carried == IF Slot(mem, n, a, "live") \/ (Slot(mem, n, a, "removed") /\ Break = "MoveCarriesMark")
                      THEN mem[<<n, a>>].f ELSE NoFrame
           taken == IF Break \in {"MoveLeavesRecord", "MoveRekeysAfter"} THEN mem ELSE [mem EXCEPT ![<<n, a>>] = NoRec]
       IN
       /\ op' = [kind |-> "move", f |-> f, a |-> a, b |-> b, phase |-> "saved", carried |-> carried,
                 marked |-> FALSE, new |-> b \notin library, ea |-> era[a], eb |-> era[b]]
       /\ mem' = taken /\ disk' = Flushed(taken)
    /\ ops' = Begun
    /\ UNCHANGED <<folder, library, era, connected, count, copy, result, owed, lost, unread, outside>>

\* The raw reaches the Trash, or the Trash refuses it.
RemoveFiles ==
    /\ op.kind = "remove" /\ op.phase = "saved"
    /\ \/ /\ op.a \in connected
          /\ folder' = [folder EXCEPT ![op.a] = @ \ {op.f}]
          /\ op' = [op EXCEPT !.phase = "moved"]
       \/ /\ op' = [op EXCEPT !.phase = "stayed"]
          /\ UNCHANGED folder
    /\ UNCHANGED <<library, era, connected, count, mem, disk, copy, result, owed, lost, unread, outside, ops>>

\* The raw arrives in the other roll's folder, or stays: a file of its name is there, or a drive went.
MoveFiles ==
    /\ op.kind = "move" /\ op.phase = "saved"
    /\ \/ /\ op.a \in connected /\ op.b \in connected /\ ~NameIn(op.f, op.b)
          /\ folder' = [folder EXCEPT ![op.a] = @ \ {op.f}, ![op.b] = @ \cup {op.f}]
          /\ op' = [op EXCEPT !.phase = "moved"]
       \/ /\ op' = [op EXCEPT !.phase = "stayed"]
          /\ UNCHANGED folder
    /\ UNCHANGED <<library, era, connected, count, mem, disk, copy, result, owed, lost, unread, outside, ops>>

\* relocate's `finished`: a frame the Trash refused is a plain record again, if this removal made
\* its mark (ImportHistoryStore.clearRemoved); the roll's count follows.
RemoveFinishes ==
    /\ op.kind = "remove" /\ op.phase \in {"moved", "stayed"}
    /\ LET n == Name(op.f) r == op.a same == r \in library /\ era[r] = op.ea
           clears == /\ op.phase = "stayed" /\ Break \notin {"MarkAfterTrash", "NoClearWhenTrashRefuses"}
                     /\ (op.marked \/ Break = "ClearsMarksItDidNotMake")
       IN
       /\ mem' = IF ~same THEN mem
                 ELSE IF clears /\ mem[<<n, r>>].st = "removed" THEN [mem EXCEPT ![<<n, r>>].st = "live"]
                 ELSE IF op.phase = "moved" /\ op.marked /\ Break = "MarkAfterTrash"
                      THEN [mem EXCEPT ![<<n, r>>].st = "removed"]
                 ELSE mem
       /\ count' = IF same THEN [count EXCEPT ![r] = Cardinality(folder[r])] ELSE count
       /\ owed' = IF op.phase = "moved" THEN owed \ {<<op.f, r>>} ELSE owed
    /\ op' = NoOp
    /\ UNCHANGED <<folder, library, era, connected, disk, copy, result, lost, unread, outside, ops>>

\* relocate's `finished`: where the frame arrived, whatever record its name had there goes
\* (ImportHistoryStore.forgetFrames), and the record carried is put where the frame is: the roll it
\* arrived in, or the roll it stayed in. Both rolls' counts follow. A new roll joins the library here.
MoveFinishes ==
    /\ op.kind = "move" /\ op.phase \in {"moved", "stayed"}
    /\ LET f == op.f a == op.a b == op.b n == Name(op.f)
           moved == op.phase = "moved"
           joins == moved /\ op.new /\ b \notin library
           lib == IF joins THEN library \cup {b} ELSE library
           eras == IF joins THEN [era EXCEPT ![b] = @ + 1] ELSE era
           aSame == a \in library /\ era[a] = op.ea
           bSame == joins \/ (b \in library /\ era[b] = op.eb)
           carries == op.carried # NoFrame /\ Break # "MoveDropsRecord"
           arrived == IF carries THEN Rec("live", eras[b], op.carried)
                      ELSE IF Break = "ArrivalKeepsMark" THEN mem[<<n, b>>] ELSE NoRec
       IN
       /\ library' = lib /\ era' = eras
       /\ mem' = IF Break = "MoveLeavesRecord" THEN mem
                 ELSE IF Break = "MoveRekeysAfter"
                      THEN IF moved /\ bSame THEN [mem EXCEPT ![<<n, a>>] = NoRec, ![<<n, b>>] = arrived] ELSE mem
                 ELSE IF moved /\ bSame THEN [mem EXCEPT ![<<n, b>>] = arrived]
                 ELSE IF ~moved /\ carries /\ aSame THEN [mem EXCEPT ![<<n, a>>] = Rec("live", era[a], op.carried)]
                 ELSE mem
       /\ count' = IF ~moved THEN count
                   ELSE [r \in Rolls |->
                           IF r = a /\ aSame THEN Cardinality(folder[a])
                           ELSE IF r = b /\ bSame /\ Break # "CountNotKept" THEN Cardinality(folder[b])
                           ELSE count[r]]
       /\ owed' = IF moved
                  THEN (owed \ {<<f, a>>}) \cup (IF op.carried = f /\ bSame /\ <<f, a>> \in owed THEN {<<f, b>>} ELSE {})
                  ELSE owed
    /\ op' = NoOp
    /\ UNCHANGED <<folder, connected, disk, copy, result, lost, unread, outside, ops>>

-----------------------------------------------------------------------------
(* The library: RollModel.removeLibraryRoll, a folder opened or added again, and the count read
   again from a folder (RollModel.loadLibraryCovers). *)

\* Remove from Rolls forgets the roll and its records; its folder stays.
RemoveFromRolls(r) ==
    /\ r \in library /\ ~result.open /\ Budget
    /\ library' = library \ {r}
    /\ mem' = [p \in Slots |-> IF p[2] = r THEN NoRec ELSE mem[p]]
    /\ owed' = {p \in owed : p[2] # r}
    /\ ops' = Begun
    /\ UNCHANGED <<folder, era, connected, count, disk, copy, op, result, lost, unread, outside>>

\* Add an existing folder, or a roll opened again: a roll with a new id, counted from its folder.
AddRoll(r) ==
    /\ Idle /\ Budget /\ r \notin library /\ r \in connected /\ folder[r] # {} /\ era[r] < MaxEra
    /\ library' = library \cup {r}
    /\ era' = [era EXCEPT ![r] = @ + 1]
    /\ count' = [count EXCEPT ![r] = Cardinality(folder[r])]
    /\ ops' = Begun
    /\ UNCHANGED <<folder, connected, mem, disk, copy, op, result, owed, lost, unread, outside>>

Recount(r) ==
    /\ Reachable(r) /\ count[r] # Cardinality(folder[r])
    /\ count' = [count EXCEPT ![r] = Cardinality(folder[r])]
    /\ UNCHANGED <<folder, library, era, connected, mem, disk, copy, op, result, owed, lost, unread, outside, ops>>

-----------------------------------------------------------------------------
(* The world outside the app. *)

Unplug(r) ==
    /\ r \in connected /\ Budget
    /\ connected' = connected \ {r}
    /\ ops' = Begun
    /\ UNCHANGED <<folder, library, era, count, mem, disk, copy, op, result, owed, lost, unread, outside>>

Replug(r) ==
    /\ r \notin connected /\ Budget
    /\ connected' = connected \cup {r}
    /\ ops' = Begun
    /\ UNCHANGED <<folder, library, era, count, mem, disk, copy, op, result, owed, lost, unread, outside>>

\* ImportHistoryStore's coalesced save: whatever the records are now goes to disk.
Save ==
    /\ disk # mem
    /\ disk' = mem
    /\ UNCHANGED <<folder, library, era, connected, count, mem, copy, op, result, owed, lost, unread, outside, ops>>

\* The process dies. The library and its counts are saved as they change (BookmarkStore.save); the
\* records come back as the file has them; whatever was under way is not finished.
Crash ==
    /\ Crashes /\ Budget
    /\ mem' = disk
    /\ copy' = NoCopy /\ op' = NoOp /\ result' = NoResult
    /\ lost' = (lost \/ mem # disk \/ copy.phase # "none" \/ op.kind # "none")
    /\ ops' = Begun
    /\ UNCHANGED <<folder, library, era, connected, count, disk, owed, unread, outside>>

\* Finder takes a raw out of a roll that can be reached, or puts one in where its name is free.
OutsideTakes(f, r) ==
    /\ OutsideEdits /\ Budget /\ r \in connected /\ f \in folder[r]
    /\ folder' = [folder EXCEPT ![r] = @ \ {f}]
    /\ outside' = TRUE /\ result' = NoResult /\ ops' = Begun
    /\ UNCHANGED <<library, era, connected, count, mem, disk, copy, op, owed, lost, unread>>

OutsidePuts(f, r) ==
    /\ OutsideEdits /\ Budget /\ r \in connected /\ ~NameIn(f, r)
    /\ folder' = [folder EXCEPT ![r] = @ \cup {f}]
    /\ outside' = TRUE /\ result' = NoResult /\ ops' = Begun
    /\ UNCHANGED <<library, era, connected, count, mem, disk, copy, op, owed, lost, unread>>

Next ==
    \/ \E asked \in SUBSET Rolls : Lookup(asked)
    \/ CloseReview
    \/ \E r \in Rolls, todo \in SUBSET Frames : StartCopy(r, todo)
    \/ \E f \in Frames : CopyOne(f)
    \/ CopyStops \/ CopyRecords
    \/ \E f \in Frames, r \in Rolls : RemoveBegins(f, r)
    \/ \E f \in Frames, a \in Rolls, b \in Rolls : MoveBegins(f, a, b)
    \/ RemoveFiles \/ MoveFiles \/ RemoveFinishes \/ MoveFinishes
    \/ \E r \in Rolls : RemoveFromRolls(r) \/ AddRoll(r) \/ Recount(r) \/ Unplug(r) \/ Replug(r)
    \/ Save \/ Crash
    \/ \E f \in Frames, r \in Rolls : OutsideTakes(f, r) \/ OutsidePuts(f, r)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* The rules. *)

\* The record, in memory or on disk, never says a frame is in a roll whose folder does not hold it.
RecordSound ==
    ~outside => \A p \in Slots :
        /\ Slot(mem, p[1], p[2], "live") => mem[p].f \in folder[p[2]]
        /\ Slot(disk, p[1], p[2], "live") => disk[p].f \in folder[p[2]]

\* A review never says a frame is in a roll unless that roll's folder holds it. (With Finder at
\* work, only while file names differ: `stat` cannot tell two raws of one name and size apart.)
InRollIsTrue ==
    (result.open /\ (~outside \/ ~SameName)) => \A f \in Frames :
        result.v[f].kind = "inRoll" => \A r \in result.v[f].rolls : r \in library /\ f \in folder[r]

\* A review never says a frame was imported into a roll that is not connected unless that roll's
\* folder holds it.
NotConnectedIsTrue ==
    (result.open /\ ~outside) => \A f \in Frames :
        result.v[f].kind = "notConnected" => \A r \in result.v[f].rolls : r \in library /\ f \in folder[r]

\* A review never says a frame was removed from a roll that still holds it, unless a crash
\* interrupted the removal or a copy put it back unrecorded. (That a roll it asked holds the frame
\* elsewhere is NothingMissed's.)
RemovedIsTrue ==
    (result.open /\ ~outside /\ ~lost /\ ~unread) => \A f \in Frames :
        result.v[f].kind = "removed" => \A r \in result.v[f].rolls : f \notin folder[r]

\* A review never offers as new, or as away or removed, a frame that a roll it asked holds.
NothingMissed ==
    (result.open /\ ~outside /\ ~lost) => \A f \in Frames :
        result.v[f].kind # "inRoll" => \A r \in result.asked : r \in library => f \notin folder[r]

\* A frame Argent put in a roll is known to the record, so it is recognised with its drive away.
Remembered ==
    (~outside /\ ~lost /\ op.kind = "none") =>
        /\ \A p \in owed : Has(mem, "live", p[1], p[2])
        /\ result.open => \A f \in Frames :
               result.v[f].kind = "new" => \A r \in library : <<f, r>> \notin owed

Symmetry == Permutations(Frames) \cup Permutations(Rolls)

=============================================================================
