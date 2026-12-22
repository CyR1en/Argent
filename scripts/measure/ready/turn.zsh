#!/bin/zsh
# turn.zsh shared COMMAND...   a build or a test run: beside others, in one of the machine's build slots, first come first served
# turn.zsh alone  COMMAND...   a measurement: nothing shared runs beside it, and none begins while one waits, so that
#                              measurements follow each other and the machine is emptied once for all of them
set -euo pipefail
zmodload zsh/system zsh/datetime
integer beat=0
(( $# >= 2 )) || { print -u2 'usage: turn.zsh shared|alone COMMAND [ARG ...]'; exit 64 }
here=${0:A:h} kind=$1; shift
turns=${ARGENT_READY_TURNS:-$(getconf DARWIN_USER_TEMP_DIR)/argent-ready-turns}
mkdir -p -m 700 $turns/queue
: >>$turns/gate; : >>$turns/machine; : >>$turns/measuring
case $kind in
  shared)
    ticket=$turns/queue/$EPOCHREALTIME-$$
    trap 'rm -f $ticket; exit 143' INT TERM HUP
    : >$ticket
    while true; do
      first=
      for other in $turns/queue/*(N); do
        if kill -0 ${other##*-} 2>/dev/null; then first=${first:-$other}; else rm -f $other; fi
      done
      [[ $first == $ticket ]] && break
      sleep 1
    done
    export ARGENT_READY_TICKET=$ticket
    exec $here/../../build-slot.zsh $0:A shared-in-slot "$@" ;;
  shared-in-slot)
    [[ -z ${ARGENT_READY_TICKET:-} ]] || rm -f $ARGENT_READY_TICKET
    unset ARGENT_READY_TICKET
    zsystem flock -f measuring $turns/measuring
    zsystem flock -u $measuring
    zsystem flock -f gate $turns/gate
    zsystem flock -r -f machine $turns/machine
    zsystem flock -u $gate ;;
  alone)
    zsystem flock -r -f measuring $turns/measuring
    zsystem flock -f gate $turns/gate
    zsystem flock -f machine $turns/machine ;;
  *) print -u2 "turn.zsh: $kind is neither shared nor alone"; exit 64 ;;
esac

# One hung command would hold every other session's turn, so one whose processes use no processor time is sampled and stopped.
unsetopt BG_NICE
typeset -A before now
tree() { ps -axo pid=,ppid=,time= | awk -v root=$child '
  { parent[$1] = $2; n = split($3, t, ":"); s = 0; for (i = 1; i <= n; i++) s = s * 60 + t[i]; used[$1] = s }
  END { for (p in parent) { q = p; while (q > 1 && q != root) q = parent[q]; if (q == root) print p, used[p] } }' }
stop() { local pids=(${(f)"$(tree | cut -d' ' -f1)"}); (( $#pids )) && kill -${1:-TERM} $pids 2>/dev/null; true }
"$@" <&0 & child=$!
trap 'stop; exit 143' INT TERM HUP
idle=${ARGENT_READY_IDLE:-180} spent=0.0 since=$SECONDS
while kill -0 $child 2>/dev/null; do
  sleep 0.2; (( ++beat % 25 )) && continue
  now=(${=$(tree)})
  for p in ${(k)now}; do spent=$(( spent + (now[$p] > ${before[$p]:-0} ? now[$p] - ${before[$p]:-0} : 0) )); done
  before=(${(kv)now})
  if (( spent >= 1 )); then spent=0.0 since=$SECONDS
  elif (( SECONDS - since >= idle )); then
    logs=$HOME/Library/Caches/argent-perf/logs; mkdir -p $logs
    print -u2 "turn.zsh: no processor time used for $idle s, so this was stopped to free the machine: $*"
    for p in ${(k)now}; do
      sample $p 1 -file $logs/stalled-$p.txt >/dev/null 2>&1 && print -u2 "  what $p ($(ps -o comm= -p $p)) was waiting for: $logs/stalled-$p.txt"
    done
    stop; sleep 2; stop KILL; exit 124
  fi
done
wait $child
