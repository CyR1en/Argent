#!/bin/zsh
# Links what a worktree needs and Git does not carry (samples, stocks, docs, the Python environment) from the main checkout.
set -euo pipefail
cd ${0:A:h:h:h:h}
main=${$(git rev-parse --path-format=absolute --git-common-dir):h}
[[ $main == $PWD ]] && exit 0
mkdir -p build
for item in docs .venv; do [[ -e $item || ! -e $main/$item ]] || ln -s $main/$item $item; done
# Clones and not links: Foundation lists no folder through a link, so tests would find no samples and no stocks.
for item in samples build/stocks; do
  [[ -L $item ]] && rm $item
  [[ -e $item || ! -e $main/$item ]] || cp -cR $main/$item $item
done
print "set up from $main"
