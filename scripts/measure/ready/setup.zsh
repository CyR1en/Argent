#!/bin/zsh
# Links what a worktree needs and Git does not carry (samples, stocks, docs, the Python environment) from the main checkout.
set -euo pipefail
cd ${0:A:h:h:h:h}
main=${$(git rev-parse --path-format=absolute --git-common-dir):h}
[[ $main == $PWD ]] && exit 0
mkdir -p build
for item in samples docs .venv; do [[ -e $item || ! -e $main/$item ]] || ln -s $main/$item $item; done
# A clone and not a link: Foundation lists no folder through a link, so the stock tests would find no stocks.
[[ -L build/stocks ]] && rm build/stocks
[[ -e build/stocks || ! -e $main/build/stocks ]] || cp -cR $main/build/stocks build/stocks
print "set up from $main"
