#!/bin/zsh
# Runs each stage's cases as zsh CASE.zsh CASE_EVIDENCE [ARG ...].
# Each case process sets its own deadline and exits nonzero on timeout.
# A pass requires exit 0 and a nonempty report without a SKIP or SKIPPED status line.
set -euo pipefail
setopt null_glob

gate=g4
if [[ ${1:-} == --g5 ]]; then
  gate=g5
  shift
fi
if (( $# < 1 )); then
  print -u2 "usage: agent-gates.zsh $gate EVIDENCE [ARG ...]"
  exit 64
fi
stage=${ARGENT_AGENT_STAGE:-1}
if [[ $stage != [1-3] ]]; then
  print -u2 'ARGENT_AGENT_STAGE must be 1, 2 or 3'
  exit 64
fi
evidence=${1:A}
shift
mkdir -p -- "$evidence"
cases_dir=${0:A:h}/$gate-cases
required=(view-frame)
if (( stage >= 2 )); then required+=(view-roll); fi
if [[ $gate == g5 ]] && (( stage >= 3 )); then required+=(develop); fi
report=$evidence/$gate.log
: > "$report"
record() { print -r -- "$*" | tee -a "$report"; }

failed=0
record "$gate stage $stage"
for name in "${required[@]}"; do
  if [[ ! -f $cases_dir/$name.zsh ]]; then
    record "missing $name.zsh"
    failed=1
  fi
done

for script in "$cases_dir"/*.zsh; do
  name=${script:t:r}
  if [[ $name == view-roll && $stage == 1 || $name == develop && $stage != 3 ]]; then continue; fi
  case_out=$evidence/$gate-cases/$name
  mkdir -p -- "$case_out"
  rc=0
  /bin/zsh "$script" "$case_out" "$@" > "$case_out/run.log" 2>&1 || rc=$?
  record "$name exit $rc ($case_out/run.log)"
  if (( rc != 0 )); then failed=1; fi
  if [[ ! -s $case_out/run.log ]]; then
    record "empty report for $name"
    failed=1
  elif /usr/bin/grep -Eiq '^[[:space:]]*skip(ped)?([[:space:]:]|$)' "$case_out/run.log"; then
    record "skipped case $name"
    failed=1
  fi
done
exit $failed
