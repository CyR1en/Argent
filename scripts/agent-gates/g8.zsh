#!/bin/zsh
set -euo pipefail
exec python3 -I "${0:A:h:h}/agent-scorecard.py" g8 "$@"
