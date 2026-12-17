#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/.."
find bake/argent_bake bake/stocks bake/papers -type f \( -name '*.py' -o -name '*.json' -o -name '*.csv' \) -print0 \
  | sort -z | xargs -0 shasum | shasum | cut -c1-16
