#!/bin/zsh
set -euo pipefail
exec python3 -B "${0:A:h}/g6-cases/wire-gates.py" g6 "$@"
