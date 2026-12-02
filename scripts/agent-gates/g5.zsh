#!/bin/zsh
# Runs each stage's cases as zsh CASE.zsh CASE_EVIDENCE [ARG ...].
# Each case must emit a report to stdout or stderr and exit 0.
exec "${0:A:h}/g4.zsh" --g5 "$@"
