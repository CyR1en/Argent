#!/bin/zsh
set -euo pipefail

if (( $# == 0 )); then
  print -u2 'usage: build-slot.zsh COMMAND [ARG ...]'
  exit 64
fi

slots="$(getconf DARWIN_USER_TEMP_DIR)/argent-build-slots"
mkdir -p -m 700 "$slots"
while true; do
  for slot in 1 2 3; do
    exec 9>>"$slots/$slot"
    if /usr/bin/lockf -s -t 0 9; then
      exec "$@"
    else
      lock_status=$?
      (( lock_status == 75 )) || exit "$lock_status"
    fi
    exec 9>&-
  done
  sleep 1
done
