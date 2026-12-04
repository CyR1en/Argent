#!/bin/zsh
set -euo pipefail
VIEW_ROLL_GATE=g5 exec "${0:A:h:h}/g4-cases/view-roll.zsh" "$@"
