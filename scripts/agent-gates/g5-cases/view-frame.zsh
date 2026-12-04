#!/bin/zsh
set -euo pipefail
VIEW_FRAME_GATE=g5 exec "${0:A:h:h}/g4-cases/view-frame.zsh" "$@"
