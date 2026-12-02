#!/bin/zsh
# Runs each stage's cases as zsh CASE.zsh CASE_EVIDENCE [ARG ...].
# Each case process sets its own deadline and exits nonzero on timeout.
# A pass requires exit 0 and a nonempty report without a SKIP or SKIPPED status line.
exec "${0:A:h}/g4.zsh" --g5 "$@"
