#!/bin/sh
# Checks ImportRecord.tla with TLC: the rules on the design as it is, then each deliberately wrong
# variant, which must break the rule it is listed with. SKILL.md beside this file says how to read
# the lines it prints.
#   verify.sh            the rules, with at most 5 things begun in a history (about 40 seconds)
#   verify.sh breaks     the wrong variants only (about 30 seconds)
#   verify.sh all        both
#   verify.sh deep       the rules, with at most 6 things begun (a few minutes)
# Each run's NAME.cfg and NAME.out stay in the work folder: $IMPORT_RECORD_CHECK_DIR, or
# $TMPDIR/argent-import-record-check.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
work=${IMPORT_RECORD_CHECK_DIR:-${TMPDIR:-/tmp}/argent-import-record-check}
sum=936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88
command -v java >/dev/null || { echo "verify: needs Java 11 or later on the PATH" >&2; exit 2; }
mkdir -p "$work"
work=$(cd "$work" && pwd)
jar=$work/tla2tools-1.7.4.jar
if [ ! -f "$jar" ]; then
  curl -sSfL -o "$jar.part" https://github.com/tlaplus/tlaplus/releases/download/v1.7.4/tla2tools.jar
  mv "$jar.part" "$jar"
fi
[ "$(shasum -a 256 "$jar" | cut -d' ' -f1)" = "$sum" ] || { echo "verify: $jar is not tla2tools 1.7.4" >&2; exit 2; }
cp "$here/ImportRecord.tla" "$work/"

RULES="TypeOK RecordSound InRollIsTrue NotConnectedIsTrue RemovedIsTrue NothingMissed Remembered"
failed=0

# run NAME SameName Crashes OutsideEdits MaxOps Break RULE...
run() {
  name=$1 same=$2 crashes=$3 finder=$4 max=$5 brk=$6; shift 6
  {
    echo "SPECIFICATION Spec"
    echo "CONSTANTS"
    echo "    Frames = {f1, f2}"
    echo "    Rolls = {a, b}"
    echo "    NoRoll = NoRoll"
    echo "    NoFrame = NoFrame"
    echo "    MaxEra = 1"
    echo "    SameName = $same"
    echo "    Crashes = $crashes"
    echo "    OutsideEdits = $finder"
    echo "    MaxOps = $max"
    echo "    Break = \"$brk\""
    echo "INVARIANTS"
    for rule in "$@"; do echo "    $rule"; done
    echo "SYMMETRY Symmetry"
    echo "CHECK_DEADLOCK FALSE"
  } > "$work/$name.cfg"
  rm -rf "$work/states-$name"
  (cd "$work" && java -XX:+UseParallelGC -cp "$jar" tlc2.TLC -workers auto -metadir "states-$name" \
      -config "$name.cfg" ImportRecord.tla > "$name.out" 2>&1) || true
}

holds() {
  run "$@"
  if grep -q "No error has been found" "$work/$1.out"; then
    echo "holds   $1  ($(grep -o '[0-9]* distinct states found' "$work/$1.out" | tail -1))"
  else
    echo "BROKEN  $1  $(grep -m1 -E 'Invariant .* is violated|Error:' "$work/$1.out" | sed 's/^Error: //')  -> $work/$1.out"
    failed=1
  fi
}

# breaks RULE SameName OutsideEdits Break: the variant must break the rule
breaks() {
  rule=$1 same=$2 finder=$3 brk=$4
  run "break-$brk" "$same" TRUE "$finder" 5 "$brk" "$rule"
  if grep -q "Invariant $rule is violated" "$work/break-$brk.out"; then
    echo "caught  $brk breaks $rule"
  else
    echo "MISSED  $brk does not break $rule  -> $work/break-$brk.out"
    failed=1
  fi
}

mode=${1:-rules}
if [ "$mode" = rules ] || [ "$mode" = all ]; then
  holds names-differ FALSE TRUE FALSE 5 none $RULES
  holds names-clash  TRUE  TRUE FALSE 5 none $RULES
  holds finder       FALSE TRUE TRUE  5 none TypeOK InRollIsTrue
fi
if [ "$mode" = deep ]; then
  holds deep-names-differ FALSE TRUE FALSE 6 none $RULES
  holds deep-names-clash  TRUE  TRUE FALSE 6 none $RULES
  holds deep-finder       FALSE TRUE TRUE  6 none TypeOK InRollIsTrue
fi
if [ "$mode" = breaks ] || [ "$mode" = all ]; then
  breaks RecordSound        FALSE FALSE MoveLeavesRecord
  breaks NotConnectedIsTrue FALSE FALSE MoveRekeysAfter
  breaks RecordSound        FALSE FALSE MarkAfterTrash
  breaks RecordSound        FALSE FALSE NoFlushBeforeFiles
  breaks RecordSound        FALSE FALSE RecordFromCard
  breaks RecordSound        FALSE FALSE LookupDuringMove
  breaks RecordSound        TRUE  FALSE ClearsMarksItDidNotMake
  breaks RecordSound        TRUE  FALSE MoveCarriesMark
  breaks InRollIsTrue       TRUE  FALSE PutBackByName
  breaks InRollIsTrue       FALSE TRUE  NoFolderCheck
  breaks RemovedIsTrue      FALSE FALSE NoClearWhenTrashRefuses
  breaks RemovedIsTrue      FALSE FALSE ArrivalKeepsMark
  breaks NothingMissed      FALSE FALSE CountNotKept
  breaks NothingMissed      FALSE FALSE CountKeptWhenCopyUnread
  breaks Remembered         FALSE FALSE MoveDropsRecord
fi
exit $failed
