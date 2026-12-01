---
name: verify-import-record
description: "Check a change to Import's record of frames already in a roll against a TLA+ model of every order of import, Move to Roll, Remove from Roll, Remove from Rolls, unplugged drives, late saves and crashes. Use when a change touches ImportHistory.swift (ImportHistoryStore, ImportedFrameIndex.findMatches), the import's lookup or recording in RollModel+Import.swift, removeFromRoll, move or canChangeFrames in RollModel+Frames.swift, removeLibraryRoll, or LibraryRoll.frameCount; or when a review shows a frame as already in a roll, removed, or new when it is not."
---

# Verify the import record

## What is guarded

**The rule.** An import's review never says a frame is already in a roll, or was imported into a roll
that is not connected, unless that roll's folder holds the frame.

**The harm.** A frame wrongly left on the card as "already in a roll" is lost when the photographer
formats the card.

The record (`Application Support/Argent/ImportHistory.json`, `ImportHistoryStore`) is a memory. A
roll's folder is the authority whenever it can be reached. The record alone answers only for a roll
whose drive is away, so it must never claim more than the folders hold, whatever the order of steps
and wherever the app dies. `ImportRecord.tla` in this folder models those steps, and TLC checks
seven rules on every history within the bounds below:

| Rule | In plain words |
|---|---|
| `RecordSound` | The record, in memory or on disk, never says a frame is in a roll whose folder does not hold it |
| `InRollIsTrue` | A review never says "already in a roll" unless that roll's folder holds the frame |
| `NotConnectedIsTrue` | A review never says "imported into a roll that is not connected" unless that roll's folder holds the frame |
| `RemovedIsTrue` | A review never says "removed from a roll" of a frame that roll still holds |
| `NothingMissed` | A review never offers as new a frame that a roll it asked holds |
| `Remembered` | A frame Argent put in a roll is in the record, so it is recognised with its drive away |
| `TypeOK` | The model's own values stay in range, and a folder holds one raw to a file name |

## Does your change touch it

Each action of the model describes one piece of Swift. If your diff touches a row's code, the check
applies to you. The last column names tests that fail when the code stops doing what the model
takes for granted: run them first.

| Code | Model action | What the model takes for granted | Tests that pin it |
|---|---|---|---|
| `ImportedFrameIndex.findMatches`, `ImportHistoryStore.reconcile` (`Sources/ArgentRoll/ImportHistory.swift`) | `Lookup`, `Verdict`, `Covered`, `PutBack` | The order: a plain record checked by `stat` (name and size) in a reachable roll, then a scan of reachable rolls the record does not cover, then a plain record for a roll that is away, then a removed mark. A removed mark counts as back only when the file's own fingerprint matches. Only rolls whose folder was reached are corrected. A roll is covered when `frameCount` equals its plain records; a nil count is never covered | `ImportHistoryTests`: `aReachableRecordNeedsAFrameOfTheRightSizeAndIsDroppedIfMissing`, `aScanBeatsOfflineAndRemovedRecordsAndOfflineBeatsRemoved`, `puttingBackARemovedFrameClearsTheMark`, `onlyRollsWithUncoveredFrameCountsAreListed`, `onlyRollsStillInTheLibraryCanMatchARecord`, `aFrameAtItsOwnPathNeverMatchesThroughTheRecordOrTheScan` |
| `RollModel.lookupImportedFrames`, `canChangeFrames` / `importHoldsFrames` (`RollModel+Import.swift`, `RollModel+Frames.swift`) | `Lookup` is one step | Nothing writes the record while the lookup reads: it waits for `frameMoveTask`, and no frame leaves a roll while an import is read, reviewed or recorded | `ImportRecordTests`: `theLookupUsesTheRecordsAndRollsAfterAFrameFinishesMoving`, `recordingWaitsForAnExistingMoveAndBlocksAnotherMove`, `forgettingARollDuringLookupWaitsToChangeTheRecord` |
| `RollModel.startCopy`, `recordImportedFrames`, `importCopyFinished`, `importCopyStopped` (`RollModel+Import.swift`) | `StartCopy`, `CopyOne`, `CopyStops`, `CopyRecords` | A frame is recorded only when its copy was read back from the folder, finished or stopped alike. Joining the library, recording and counting are one main-actor turn. A roll forgotten meanwhile stays forgotten. A folder that cannot be read back leaves the roll's `frameCount` nil | `ImportRecordTests`: `aCompletedCopyRecordsItsVerifiedOutcomesOnlyWhenTheCopiesExist`, `aCompletedCopyWhoseFolderDisappearsInvalidatesTheExistingRollCount`, `aRollForgottenDuringRecordingStaysForgotten`, `quitWaitsForAStoppedCopyToRecordAndFlushItsLandedFrame` |
| `RollModel.removeFromRoll`, `relocate` (`RollModel+Frames.swift`); `ImportHistoryStore.markRemoved`, `clearRemoved`, `flush` | `RemoveBegins`, `RemoveFiles`, `RemoveFinishes` | The mark is made and flushed before any raw goes to the Trash. Afterwards only marks this removal made are cleared, for frames that stayed | `ImportRecordTests`: `theTrashSeesTheSavedMarkAndARefusedFrameKeepsItsPlainRecord`, `theTrashRefusingADifferentFrameWithTheSameNamePreservesTheOldMark`, `aTrashedFrameIsMarkedRemovedAndNamesItsRoll`; `ImportHistoryTests`: `markingRemovedReturnsOnlyTheNamesNewlyMarked` |
| `RollModel.move`, `moveFrames`, `relocate`; `ImportHistoryStore.takeFrames`, `forgetFrames`, `record`, `flush` | `MoveBegins`, `MoveFiles`, `MoveFinishes` | The record is taken out of the roll and flushed before any raw moves. Afterwards the arriving name's old record in the roll it arrived in is forgotten, plain records are put where the frame is (arrived or stayed), marks are dropped, and both rolls' `frameCount` are right before `finished` returns | `ImportRecordTests`: `aMoveSeesTheSavedRemovalAndKeepsAFrameWhoseNameIsTaken`, `anUnrecordedArrivalForgetsTheDestinationsOldMark`, `aMoveDropsOldRemovedRecordsForFramesWithTheSameName`, `bothRollsHaveTheirFrameCountsBeforeAnyCoverReread`, `forgettingRollsInFlightDoesNotRestoreTheirRecords` |
| `RollModel.removeLibraryRoll` (`RollModel+Library.swift`); `ImportHistoryStore.removeRoll` | `RemoveFromRolls`, `AddRoll`, `era` | Forgetting a roll forgets its records. A folder added again is a roll with a new id, which the old records do not count for | `ImportRecordTests`: `forgettingARollClearsItsPlainAndRemovedRecordsAndTheFramesAreNew`; `ImportHistoryTests`: `onlyRollsStillInTheLibraryCanMatchARecord` |
| `ImportHistoryStore`'s queue, `scheduleSave`, `save`, `flush`, `load`; `RollModel.finishWritesForQuit` | `mem`, `disk`, `Save`, `Crash` | Changes apply in order; a save writes all of them; a crash leaves what the file had. `BookmarkStore` saves the library and its counts as they change | `ImportHistoryTests`: `flushSavesAllQueuedChangesOnceEvenWhenASaveIsDue`, `severalChangesAreSavedTogetherWithoutFlushing`; `ImportRecordTests`: `quitWaitsForMovedRecordsToBeSavedUnderTheirNewRoll` |
| `RollModel.unavailableRolls`, `BookmarkStore.folderResolver` | `Lookup(asked)`, `connected`, `Unplug`, `Replug` | A roll the app believes is away is not touched, even if it is back | `ImportRecordTests`: `anUnreachableRollKeepsItsMatchesWithoutBeingAsked` |

Also covered, though no row names it: any new code that writes `ImportHistoryStore`, moves or deletes a
raw in a roll's folder, or sets `LibraryRoll.frameCount`. A new writer is a new action.

Not modelled, and so not this check's business: the review's own state (`ImportReview`), strings,
the panel and the cells.

## Run it

From the repository's root. The model check needs Java 11 or later (`java -version`) and, the first
time, the network: it downloads TLC 1.7.4 (2.3 MB) and refuses a file whose SHA-256 is not the one
`verify.sh` pins.

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift test --filter 'ImportHistoryTests|ImportRecordTests'     # the code still does what the model assumes
.claude/skills/verify-import-record/verify.sh all              # the rules, then each wrong variant: about a minute
```

`verify.sh` alone checks the rules, `verify.sh breaks` the wrong variants. It prints one line for each run and exits
1 if any line is `BROKEN` or `MISSED`:

- `holds   names-differ (… distinct states found)`: every rule held on every history of that run.
- `BROKEN  names-clash  Invariant RecordSound is violated`: a rule failed. The line ends with the
  path of TLC's output, which holds the shortest history that breaks it.
- `caught  MarkAfterTrash breaks RecordSound`: a deliberately wrong variant failed as it must.
- `MISSED  …`: a wrong variant passed. The model has lost the ability to see that mistake.

The three rule runs: `names-differ` (each frame its own file name), `names-clash` (the frames share
one name and size, as when the camera's counter comes round), and `finder` (Finder takes raws out
of rolls and puts them in behind the app; only `InRollIsTrue` is asked of it). Each run's config
(`NAME.cfg`) and output (`NAME.out`) stay in the work folder, `$TMPDIR/argent-import-record-check`
unless `IMPORT_RECORD_CHECK_DIR` names another.

## Read the result

Read every result with the `/statechart` skill, a failed run and a passed one alike. Give it
`ImportRecord.tla`, the `.cfg` of the run you are reading from the work folder, and `view.mjs` from
this folder as its view. The view puts each state and step in the photographer's words: rolls `a`
and `b` read as Kyoto and Tokyo, a state as "Kyoto is empty; the record says frame 1 is here", a
step as "you choose Move to Roll". For a rule that breaks it gives the shortest path to the break.
The full model has millions of states, more than a chart can hold, so a pass gives the rules that
hold and the state count; for a drawing of the whole graph use one frame, one roll and `MaxOps = 2`.

Then decide what a `BROKEN` line means. Replay its path against the real code, one step for each
action, as a test in `Tests/ArgentAppTests/ImportRecordTests.swift` (its helpers drive `RollModel`
through an import, a move, a removal and a lookup).

- A step cannot happen in the code (a guard forbids it, two steps are really one, a value cannot
  occur): the model is wrong. Fix the model, say what was wrong, rerun.
- Every step happens and the record or the review ends up false: it is a bug in the code. Report
  the path in the app's words and the harm. Do not weaken a rule, add an assumption or shrink a
  bound to get a pass.

A failing test from the table before any model run means the code no longer does what an action
takes for granted. Either the change is a mistake, or the model must change first (next section):
a model check that still describes the old code proves nothing about the new.

## When the change is intended

1. Change the action to say what the code now does. Keep one step of the model one step nothing
   else can come between in the code. If the code now awaits, hops actors or drops a guard between
   two things the model does in one step, split the step. Name the Swift in the action's comment.
2. Change a rule only when the promise itself changed on purpose, and say where that was decided
   (the docs' Roll workflow, section 29).
3. Give each new guard or ordering a wrong variant: a `Break = "…"` branch in the action and a
   `breaks RULE …` line in `verify.sh`, so the check can still fail the day someone removes it.
4. Update the table above and the tests it names.
5. Run both commands. Then move the sync commit below to the commit you checked, and only then.

## Bounds, assumptions, and what a pass does not cover

- Two frames, two folders that can be rolls, each folder joining the library at most once more
  under a new id, and at most five things begun in a history (a copy, a move, a removal, forgetting
  or adding a roll, unplugging, plugging in, a crash, a Finder edit). `verify.sh deep` allows six and
  takes about three minutes; it held on 46 million states on 2026-11-30. Longer histories and more
  frames or rolls are not checked.
- Byte sizes are taken as equal, the worst case for the `stat` check. Capture time and camera
  model are folded into the frame's identity.
- The lookup is one instant. A drive that goes away halfway through a lookup is not modelled.
- `BookmarkStore` is taken to save the library and its counts at once, and `KeeperCopy`,
  `FrameFiles` and the Trash to do what they report.
- With Finder at work only `InRollIsTrue` is promised, and only while file names differ: a raw
  replaced behind the app by a different raw of the same name and byte size is taken for the one
  the record knows. A raw deleted in Finder from a roll whose drive is then unplugged still reads
  "imported, not connected".
- `NothingMissed`, `Remembered` and `RemovedIsTrue` are not promised after a crash that interrupted
  an update, nor `RemovedIsTrue` after a copy whose folder went away before it could be recorded.
  The record then says too little, never too much: `RecordSound`, `InRollIsTrue` and
  `NotConnectedIsTrue` hold through every crash.
- Importing from a folder that is itself a roll (a file never matches itself) is pinned by a test,
  not modelled. The review's defaults and wording are not modelled.

## Sync

Last confirmed to describe the code at commit `f61a2b8b` on 2026-11-30.

Covered files: `Sources/ArgentRoll/ImportHistory.swift`, `Sources/ArgentApp/RollModel+Import.swift`
(`lookupImportedFrames`, `startCopy`, `recordImportedFrames`, `importCopyFinished`,
`importCopyStopped`), `Sources/ArgentApp/RollModel+Frames.swift` (`canChangeFrames`,
`removeFromRoll`, `moveFrames`, `move`, `relocate`, `noteFramesLeft`, `noteFramesArrived`),
`Sources/ArgentApp/RollModel+Library.swift` (`removeLibraryRoll`), `Sources/ArgentApp/RollModel.swift`
(`finishWritesForQuit`).

To see what changed since: `git log f61a2b8b..HEAD -- <the covered files>`. Changes there that
this skill did not check are `/maintain-formal-verification-skill`'s to bring back in line.
