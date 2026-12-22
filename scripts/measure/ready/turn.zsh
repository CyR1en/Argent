#!/bin/zsh
# turn.zsh shared COMMAND...   a build or a test run: beside others, in one of the machine's build slots, first come first served
# turn.zsh alone  COMMAND...   a measurement: nothing shared runs beside it, and none begins while one waits, so that
#                              measurements follow each other and the machine is emptied once for all of them
set -euo pipefail
zmodload zsh/system zsh/datetime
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
"$@"
