#!/bin/zsh
set -euo pipefail
setopt null_glob

if (( $# < 1 )); then
  print -u2 'usage: agent-gates.zsh g3 EVIDENCE [ARG ...]'
  exit 64
fi

export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
export ARGENT_REMOVE_GOLDENS=/nonexistent
mkdir -p -- "$1"
evidence=$(mktemp -d "${1:A}/g3.XXXXXXXX")
shift
cd -- "${0:A:h:h:h}"
print -r -- "G3 evidence $evidence"
git rev-parse HEAD > "$evidence/head.txt"
sw_vers > "$evidence/os.txt"
df -g /Users > "$evidence/disk.txt"

result=0
/usr/bin/time -p scripts/build-slot.zsh swift test --filter ArgentAgentHandlerTests \
  --xunit-output "$evidence/g3.xml" </dev/null > "$evidence/tests.log" 2>&1 || result=$?
print -r -- "handler tests exit $result ($evidence/tests.log)"
(( result == 0 )) || exit "$result"

/usr/bin/time -p scripts/verify-agent-edit-orders.sh all > "$evidence/orders.log" 2>&1 || result=$?
print -r -- "edit orders exit $result ($evidence/orders.log)"
(( result == 0 )) || exit "$result"

cases=(scripts/agent-gates/g3-cases/*.zsh)
if [[ ! -f scripts/agent-gates/g3-cases/adjust-open-frame.zsh ]]; then
  print -u2 'missing adjust-open-frame.zsh'
  exit 1
fi
for script in "${cases[@]}"; do
  case_evidence="$evidence/${script:t:r}"
  mkdir -p -- "$case_evidence"
  case_status=0
  zsh "$script" "$case_evidence" "$@" > "$case_evidence/run.log" 2>&1 || case_status=$?
  print -r -- "${script:t:r} exit $case_status ($case_evidence/run.log)"
  if (( case_status != 0 )) || [[ ! -s $case_evidence/run.log ]]; then result=1; fi
done

exit "$result"
