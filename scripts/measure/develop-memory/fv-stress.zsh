#!/bin/zsh
set -uo pipefail
EVIDENCE=${1:?usage: fv-stress.zsh EVIDENCE}
here=${0:A:h}
source $here/lib.zsh
[[ -n ${ARGENT_LOCK_HELD:-} ]] || { lock_acquire; trap lock_release EXIT }
logs=$EVIDENCE/logs/s
mkdir -p $logs
roll=$EVIDENCE/rolls/mixed-b
n=0
for kind runs in s1 3 s2 3 s3 2 s4 2 s5 2; do
  for run in {1..$runs}; do
    (( n++ ))
    ${kind}_run $logs/$(printf %02d $n)-$kind-$run $roll
    print "S $n of 12: $(cut -f2- $logs/runs.tsv | tail -1 | cut -c1-160)"
  done
done
