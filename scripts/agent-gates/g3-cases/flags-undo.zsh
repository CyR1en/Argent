#!/bin/zsh
set -euo pipefail

evidence=${1:A:h}
python3 -I - "$evidence" <<'PY'
from pathlib import Path
import sys
import xml.etree.ElementTree as ET

evidence = Path(sys.argv[1])
report = evidence / "g3-swift-testing.xml"
if not report.exists():
    report = evidence / "g3.xml"
passed = {
    test.attrib["name"].split("(", 1)[0].split("/")[-1]
    for test in ET.parse(report).iter("testcase")
    if "AgentFlagsUndoTests" in test.attrib.get("classname", "")
    and all(test.find(tag) is None for tag in ("failure", "error", "skipped"))
}
required = {
    "batchFlagsMatchTheHandStoreAndReopen",
    "batchUndoRestoresEditsAndFrameControls",
    "nativeFlagsAdvanceTheRevisionOnlyOnChange",
    "flagsAreValuesAndRepeatedRevisionsAreRefused",
    "filteredBatchAndUndoPreserveEverySelectedFrame",
    "unflaggedFilterCannotFillAnEmptySelection",
    "nativeUndoRepairsTheFilteredSelectionAndCanRedo",
    "mixedBatchLeavesStaleAndHeldFramesOut",
    "closedStepBelongsToItsConnectionAndAHandEditBreaksTheRun",
    "changedRevisionsRejectUndoEvenWithTheSameFlagsAndTopGroup",
    "redoKeepsOwnershipAndAnAgentUndoHasItsOwnStep",
    "mixedRunOfThreeBecomesOneNativeUndoStep",
    "writesRespectRestorationGrantAndHeldGestures",
    "rollLookUndoKeepsOwnershipAndStopsAtAnUnrelatedHandStep",
    "undoRefusesOutdatedBaselineAfterReset",
    "undoAllowsUpdatedStockWithoutADependentPin",
    "undoRollLookRefusesAnOutdatedPinOnAFollowingFrame",
    "popoverUndoesBothStepsAfterNativeRedo",
    "popoverUndoesThreeStepsAfterTwoNativeRedos",
    "nativeRedoKeepsTheHandEditBoundary",
    "unverifiedRedoDoesNotRelinkAgentSteps",
    "nativeUndoLeavesTheRemainingRunAvailableInThePopover",
    "initiatingConnectionCanUndoARedoneAdjustment",
    "rollLookThenUncapturedFrameAcceptsNativeRedo",
    "rollLookThenPasteAcceptsNativeRedo",
    "rollLookThenPendingSkyAcceptsNativeRedo",
    "rollLookThenTwoUncapturedFramesAcceptsNativeRedo",
    "rollLookBridgesCapturedAndUncapturedFramesOnRedo",
    "replayingOnlyTheLookLeavesItUndoable",
    "twoRollLooksWithAFrameStepAcceptNativeRedo",
    "handEditAfterRollAndFlagRedoEndsTheRun",
    "rawChangeBeforeRollAndFlagRedoCannotRefreshTheFlagReceipt",
    "stockReloadBetweenUndoAndRollRedoDoesNotVerifyTheRun",
    "interleavedFramesAcceptPartialAndCompleteNativeRedo",
    "multiFrameBatchKeepsItsPlaceInARedoneRun",
    "newAgentStepAfterNativeUndoContinuesTheRemainingRun",
    "handStepAfterNativeUndoKeepsThePopoverUnavailable",
    "popoverCanTakeBackTheRunAgainAfterOneNativeUndo",
    "nativeRedoPreservesTheOwnersOfAJoinedRun",
}
missing = required - passed
if missing:
    raise SystemExit(f"Missing passing flag and undo cases: {', '.join(sorted(missing))}")
for name in sorted(required):
    print(f"Passed {name}")
PY
