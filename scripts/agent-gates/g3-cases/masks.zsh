#!/bin/zsh
set -euo pipefail

evidence=${1:A:h}
report="$evidence/g3-swift-testing.xml"
[[ -f $report ]] || report="$evidence/g3.xml"
python3 -I - "$report" <<'PY'
import sys
import xml.etree.ElementTree as ET

passed = {
    case.attrib["name"].split("(", 1)[0].split("/")[-1]
    for case in ET.parse(sys.argv[1]).iter("testcase")
    if case.find("failure") is None and case.find("skipped") is None
}
required = {
    "linearGradientPinsOffScreenAndMatchesTheInspectorAfterReopen",
    "batchWritesStillWaitForTheirSaveReceiptByDefault",
    "radialPlacementUsesUprightAspectAndStaleLensReferenceIsRefused",
    "smartKindsReturnPendingAndStoreTheirFill",
    "smartFillWaitsForThePersonsGesture",
    "pendingSkyFillFollowsItsFrameWhenAnotherFrameMoves",
    "maskRefusalNamesSettingsWhenItOpensDuringPreparation",
    "savedUnfinishedMaskIsTheOnlyDevelopIssue",
    "nativeUndoLeavesAPersonsGradientPressInProgress",
    "sharedAdmissionRefusesMaskCallsWhileRestoring",
    "undoBeforeTheFillDiscardsItAndRestoresThePin",
    "rawReplacementDiscardsTheOldFill",
    "aNewRollOpeningDiscardsTheOldFill",
    "unsuccessfulSmartFillsRemainReadable",
    "missingModelsDoNotPlaceAMaskOrOpenSettingsAndStatusNamesVision",
    "updateAndDeleteEachHaveOneUndoAndKeepCompareToAuto",
    "seventeenthMaskIsRefusedAndRenamingACompoundMaskKeepsItsComponents",
    "theMaskLiesOnTheSamePartOfACroppedPicture",
}
if missing := required - passed:
    raise SystemExit(f"Missing passing mask edit cases: {', '.join(sorted(missing))}")
for case in sorted(required):
    print(case)
PY
