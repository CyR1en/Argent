#!/bin/zsh
# turn.zsh shared COMMAND...   a build or a test run: beside others, in one of the machine's build slots
# turn.zsh alone  COMMAND...   a measurement: nothing shared runs beside it, and none begins while it waits
set -euo pipefail
zmodload zsh/system
(( $# >= 2 )) || { print -u2 'usage: turn.zsh shared|alone COMMAND [ARG ...]'; exit 64 }
here=${0:A:h} kind=$1; shift
turns="$(getconf DARWIN_USER_TEMP_DIR)/argent-ready-turns"
mkdir -p -m 700 $turns
: >>$turns/gate; : >>$turns/machine
case $kind in
  shared) exec $here/../../build-slot.zsh $0:A shared-in-slot "$@" ;;
  shared-in-slot)
    zsystem flock -f gate $turns/gate
    zsystem flock -r -f machine $turns/machine
    zsystem flock -u $gate ;;
  alone)
    zsystem flock -f gate $turns/gate
    zsystem flock -f machine $turns/machine ;;
  *) print -u2 "turn.zsh: $kind is neither shared nor alone"; exit 64 ;;
esac
"$@"
