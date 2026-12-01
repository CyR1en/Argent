#!/bin/zsh
set -euo pipefail
unsetopt BG_NICE

if (( $# == 0 )); then
  print -u2 'usage: build-slot.zsh COMMAND [ARG ...]'
  exit 64
fi

forward_signal() {
  pending_signal=$1
  if [[ -n $child ]]; then
    kill -s "$1" "$child" 2>/dev/null || true
  fi
}

run_command() {
  local child='' pending_signal='' command_status
  trap 'forward_signal INT' INT
  trap 'forward_signal TERM' TERM
  # An asynchronous job starts with SIGINT ignored.
  ( trap - INT; exec "$@" ) 9>&- <&0 &
  child=$!
  [[ -z $pending_signal ]] || forward_signal "$pending_signal"

  # A trap can interrupt wait before the child has exited.
  while true; do
    pending_signal=''
    command_status=0
    wait "$child" || command_status=$?
    [[ -n $pending_signal ]] || exit "$command_status"
  done
}

slots="$(getconf DARWIN_USER_TEMP_DIR)/argent-build-slots"
mkdir -p -m 700 "$slots"
while true; do
  for slot in 1 2 3; do
    exec 9>>"$slots/$slot"
    if /usr/bin/lockf -s -t 0 9; then
      run_command "$@"
    else
      lock_status=$?
      (( lock_status == 75 )) || exit "$lock_status"
    fi
    exec 9>&-
  done
  sleep 1
done
