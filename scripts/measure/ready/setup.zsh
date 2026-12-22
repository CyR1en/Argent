#!/bin/zsh
# Links what a worktree needs and Git does not carry (samples, stocks, docs, the Python environment) from the main checkout.
set -euo pipefail
cd ${0:A:h:h:h:h}
main=${$(git rev-parse --path-format=absolute --git-common-dir):h}
[[ $main == $PWD ]] && exit 0
mkdir -p build
for item in samples docs .venv build/stocks; do [[ -e $item || ! -e $main/$item ]] || ln -s $main/$item $item; done
print "linked from $main"
