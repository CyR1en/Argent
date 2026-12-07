#!/bin/zsh
# Provisions archived Schema 2 stock revisions outside the disposable build/stocks tree
# so clean checkouts, rebakes, and release builds always bundle legacy revisions needed
# by pinned pre-Schema-3 recipes (StockArchive).
set -euo pipefail
cd "$(dirname "$0")/.."

LEGACY_COMMIT="39cb1fc71cb22f55bdb1da3ecfa543ec7e0e8ba4"
ARCHIVE_ROOT="${ARGENT_STOCK_ARCHIVE_DIR:-build/stock-archives}/Archive"
STAMP_FILE="$ARCHIVE_ROOT/.stamp"
PYTHON="${ARGENT_PYTHON:-.venv/bin/python}"

typeset -A LEGACY_DIGESTS=(
  argent-neutral            7a848b927208c2749667c5056ae7619b67423a664fb8cdb59b2cf940096fe007
  cinestill-800t            7050c5438a026ffb7738e0a1fa24986098424a8efb25e6ecb8508074b1c29709
  fujifilm-c200             fc1d0a8afc618b60622ae501c578dfad2859fa7b93e743a0842f91b17e6b20ab
  fujifilm-pro-400h         ed456acfd7718ab0f68bd2fd59bf8ccdba93e6cf04f79bceb10356e1e47b1458
  fujifilm-superia-400      86087c9ddb1f5c7261e3166f880cdcd7fcc270ccca4ff9f900affc038f3bbb32
  kodak-colorplus-200       5c2a8c92cbd846fa6d9ede47e104cd2f5187c3d16e49f2a7b403d95103ab9c0b
  kodak-ektar-100           f479cdcf68aac09d13acd09ae6dc20c32fdfb52ebd2a0823c95b4ff70152242e
  kodak-gold-200            9f19786fb67f4439cf33ce9cfbd4478aa40afa3eaa97b373060bee1847877842
  kodak-portra-160          d9116edad0c815bda005cb9e5c8c452c28223443a134a58769c95c5ca24eb147
  kodak-portra-160-natural  7f981496b256fbeff6d7252bcd58c219d7c562ed18d44dc26c2e97a1857f9740
  kodak-portra-400          6f97a4fb984d43abc39f340cac8bd670638c4d7189f496c238512121f8b3bd9e
  kodak-portra-800          814fd761f0a9fbd157f0b6a9d583f4b22c3c4db05b2d3bd0bef5108ada9939e7
  kodak-ultramax-400        04bcc447e7182e3fd6121a05d3f6a44788c6bb7e3cbc2d04dbff2204491d4b83
  kodak-vision3-500t        80f52a7153725c1e5dc8707ed37d856dcef9b36cf954af1e5fbc0c0f22a02c45
  kodak-vision3-500t-cinema 3d726a30984ef342842b507a49c84c0d1e2637a371661b032587c64c33cdad2a
)

all_present() {
  [[ -f $STAMP_FILE && $(<"$STAMP_FILE") == "$LEGACY_COMMIT" ]] || return 1
  for id digest in "${(@kv)LEGACY_DIGESTS}"; do
    [[ -f "$ARCHIVE_ROOT/$id/$digest/stock.json" ]] || return 1
  done
  return 0
}

if all_present; then
  exit 0
fi

if ! git cat-file -e "$LEGACY_COMMIT^{commit}" 2>/dev/null; then
  echo "warning: legacy stock commit $LEGACY_COMMIT unavailable in this checkout; skipping legacy archive provisioning" >&2
  exit 0
fi

if [[ ! -x $PYTHON ]]; then
  echo "error: $PYTHON is missing; cannot provision legacy stock archives" >&2
  exit 1
fi

tmp=$(mktemp -d "${TMPDIR:-/tmp}/argent-legacy-archive.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

git archive "$LEGACY_COMMIT" bake | tar -x -C "$tmp"
PYTHON_ABS="${PYTHON:a}"
(cd "$tmp/bake" && "$PYTHON_ABS" -m argent_bake bake --all --size 65 --out "$tmp/out")

mkdir -p "$ARCHIVE_ROOT"
for id digest in "${(@kv)LEGACY_DIGESTS}"; do
  src="$tmp/out/$id"
  [[ -f "$src/stock.json" ]] || { echo "error: legacy bake missing $id" >&2; exit 1; }
  dest="$ARCHIVE_ROOT/$id/$digest"
  staging="$ARCHIVE_ROOT/.staging-$id-$$"
  rm -rf "$staging"
  mkdir -p "$staging"
  cp "$src/stock.json" "$src"/*.lut3d "$staging/"
  mkdir -p "$ARCHIVE_ROOT/$id"
  rm -rf "$dest"
  mv "$staging" "$dest"
done

echo "$LEGACY_COMMIT" > "$STAMP_FILE"
