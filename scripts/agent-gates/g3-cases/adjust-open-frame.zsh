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
tests = list(ET.parse(report).iter("testcase"))
passed = {
    test.attrib["name"].split("(", 1)[0].split("/")[-1]
    for test in tests if test.find("failure") is None and test.find("skipped") is None
}
required = {
    "firstEditMatchesInspectorAfterReopenAndUndo",
    "preservesOmittedValuesAndRefusesARepeatedRevision",
    "rangeErrorNamesTheControlAndBothLimits",
    "aLockedSidecarAndAFailedJournalHaveDifferentOutcomes",
    "opensItsOwnUndoGroupAfterThePersonsGroupCloses",
    "doesNotEndTheHeldSlider",
    "restoringRollRejectsTheWriteUntilRestoreEnds",
    "cancellationAfterApplicationLeavesTheExactSaveQueued",
    "realHandlerRechecksAWaitingOpenFrame",
    "undoLeavesEarlierWriteArgumentsStale",
    "ratedAtRoundTripInvalidatesAnUnreadRevision",
    "undoKeepsTheSliderHeldOnTheSameFrame",
    "undoKeepsDrawingAMaskUntilThePersonReleasesIt",
    "undoAndRedoLeaveAHeldCurveOutOfTheSavedStep",
    "redoKeepsTheAutoPinOfTheMaskBeingDrawn",
    "sharedPutBackLeavesAHeldLensValueOutOfTheRestoredEdit",
    "rawReadinessDistinguishesSettlingFromUnavailable",
    "firstRestoreAdvancesTheReferenceOnlyWhenItRestoresAChange",
    "removingAFrameEndsTheOldOpeningAndItsTypedParts",
    "revisionsAdvanceForTheInspectorPasteResetAndRestore",
    "anAppliedEditCanStillBeSavingAtTheDeadline",
}
missing = required - passed
if missing:
    raise SystemExit(f"Missing passing cases: {', '.join(sorted(missing))}")
print(f"Passed {len(required)} required open-frame edit cases in {report}")
for name in sorted(required):
    print(name)
PY
