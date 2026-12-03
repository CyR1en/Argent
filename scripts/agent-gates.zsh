#!/bin/zsh
set -euo pipefail

if (( $# < 2 )) || [[ $1 != g[1-8] ]]; then
  print -u2 'usage: agent-gates.zsh g1|g2|g3|g4|g5|g6|g7|g8 EVIDENCE [ARG ...]'
  exit 64
fi

gate=$1
shift
exec "${0:A:h}/agent-gates/$gate.zsh" "$@"
