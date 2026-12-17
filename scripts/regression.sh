#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

ARGENT_SAMPLES_DIR=$root/samples ARGENT_SAMPLES_MANIFEST=$root/scripts/samples.manifest scripts/fetch-samples.sh --check

python3 scripts/regression.py unlisted scripts/regression-tests.txt Tests

out=${ARGENT_REGRESSION_OUT:-${TMPDIR:-/tmp}/argent-regression}
mkdir -p "$out"
modules=$(python3 scripts/regression.py modules scripts/regression-tests.txt)
for module in $modules; do rm -f "$out/$module.xml" "$out/$module-swift-testing.xml"; done
rm -f "$out/log.txt"

for name in $(env | sed -n 's/^\(ARGENT_[A-Za-z0-9_]*\)=.*/\1/p'); do unset "$name"; done

# One test module at a time: SwiftPM runs each in its own process, and each would overwrite the
# other's report.
status=0 reports=()
for module in $modules; do
  filter=$(python3 scripts/regression.py filter scripts/regression-tests.txt "$module")
  swift test "$@" --filter "$filter" --xunit-output "$out/$module.xml" 2>&1 | tee -a "$out/log.txt" || status=$?
  reports+=("$out/$module-swift-testing.xml")
done
python3 scripts/regression.py check scripts/regression-tests.txt "$out/log.txt" "${reports[@]}" || status=1
if [ "$status" -ne 0 ]; then
  echo "error: real-RAW regression suite failed; report and log in $out" >&2
fi
exit "$status"
