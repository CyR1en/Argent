#!/bin/zsh
# Provisions archived stock revisions outside the disposable build/stocks tree so clean checkouts, rebakes and
# release builds always bundle every released revision a pinned recipe may name (StockArchive): the Schema 2 stocks
# pre-Schema-3 recipes name, and each Schema 3 emulationRevision a later bake replaced. A revision is the bake tree of
# the commit that released it, baked again at 65^3 and filed as Archive/<id>/<Stock.digest>/ with every file it
# needs, checked to load (scripts/stock-archive.py check); the app loads one only when its digest matches. Each
# provisioned commit is a line of the stamp file, and a stamped revision that no longer checks is baked again.
# scripts/build-app.sh bundles them, sharing the files the bundled stocks hold byte for byte.
set -euo pipefail
cd "$(dirname "$0")/.."

ARCHIVE_ROOT="${ARGENT_STOCK_ARCHIVE_DIR:-build/stock-archives}/Archive"
STAMP_FILE="$ARCHIVE_ROOT/.stamp"
# Absolute, as the bake runs it inside the released commit's tree.
PYTHON="${${ARGENT_PYTHON:-.venv/bin/python}:a}"

# Schema 2, the last bake before Schema 3.
LEGACY_COMMIT="39cb1fc71cb22f55bdb1da3ecfa543ec7e0e8ba4"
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

# 2026-12-06-schema3 as main released it (its bake tree is the same from 00f9646c to 08870c3e), replaced by
# 2026-12-08-schema3, where every capture light exposes through the stock's own matrix. Only the manifests differ: the
# LUTs are byte-identical.
SCHEMA3_20261206_COMMIT="08870c3e90853f919f626d00658f1d2f8555b42f"
typeset -A SCHEMA3_20261206_DIGESTS=(
  argent-neutral            dae5bfa1eb3742b802ac76755ec3547e5566c768abbcb70eae100915b40e049f
  cinestill-800t            fc268a7af1fcf32814fc34e5529e3ee322a79c65dad0eabcf67aba34e86fd6a7
  fujifilm-c200             b9503fcd4a860ef905bf826af4a87289b552ab9f469dd390bba3f993e371fb65
  fujifilm-pro-400h         71b4d3c62d187b202f3fbce57981c43f69152da05759e98f9a720ef60f05ab3b
  fujifilm-superia-400      24a7445974d7ef372597e9cec4f2b4209f04896f464fed02cab864568bf7c610
  kodak-colorplus-200       c2422e7b28b69e14df9801ae3fe33d5258cfa546a643e6028329721b75db62e6
  kodak-ektar-100           f20079f4d208f1176cbf188940ef97792adaba0c96a57273c76f6c0910545ea9
  kodak-gold-200            47a08a21941986ec027e699e927afe36c55ace400487d5c7e8e71c0cf8f86e5d
  kodak-portra-160          f9a536e5f8a7b41464647d2749dbea654a477c5b79963247c844793bb8931211
  kodak-portra-160-natural  44dcf84f1688da0eae08ea543df15f93047d29223f8d3f5fb6852b8b448daefb
  kodak-portra-400          29b342e9399b86b3852b58ac317e1fdf535984e8445d86d0137b8bd38f5f7fe2
  kodak-portra-800          96bab6d5d3297660de3b7b1c49ac13a158b87d27a3f378956fbf5d86ee26edf8
  kodak-ultramax-400        3069f323fdf025008bd3f9c4445f4c43b41e9eaf4f085fa1ed6b84d316796517
  kodak-vision3-500t        4e509213342665dcec932c6f08a28b15f534cf49e5cced4f5769d28be1634633
  kodak-vision3-500t-cinema f2a9e95d6e196f39eeeef80cb798e92249478c27f5db89382ca79f6256565ec2
)

# 2026-12-08-schema3, before capture lights gained a print-weighted fit. Its LUTs are unchanged.
SCHEMA3_20261208_COMMIT="c69a7893b2acb9f79e917b9a2a3ccf021dffe46b"
typeset -A SCHEMA3_20261208_DIGESTS=(
  argent-neutral            5d8c04d4dc68c8ef281cfb8316a4718525f12a76a2db591a4b2930406f9ebe72
  cinestill-800t            b3dbc140445bb8f41e45b8e6ad7a4d1de8d3181c56567db6bc8f095b6c76edf4
  fujifilm-c200             a4d5a5cd3cabc5a3410a28080003e0ff5e606b3fd46d9255c0170d62b3765439
  fujifilm-pro-400h         1fa0b06f40c2a5142c4618c192aacefe026bc6833472f3b614b3c555442e9ae7
  fujifilm-superia-400      c861abf86e9d59acb99e1fc0f955a11256064c0261f380663ef0910a8db896d3
  kodak-colorplus-200       e19686c7e7636153ab4c8d873ca6fa38f9a818109832ebb3915f70d2d267e19a
  kodak-ektar-100           c3ab1212d91c0c4d672c00292dd5710fc7e4f58d7e7f33cf9a77ce41e210eb5a
  kodak-gold-200            c01f6d6f7faf9994ecbcd28e79b6dd925b3dfc839606cdea7c20771a22a65215
  kodak-portra-160          cc1eb9d2ffff0c4894d4ef72dbbd75b85a8e4c6eed7ba06fb59c7479a88016ff
  kodak-portra-160-natural  00052c6db082df6fe42ed078765b5b3c4687f9408c905f074ef164d327450620
  kodak-portra-400          f9fd577c65d2db2f425d11d6754396832d673d0a2c90e3d28ef903619fbac120
  kodak-portra-800          86602b3f7078e7314bcccb0f8fa7f8d575120652513546efe07f268a31e7640b
  kodak-ultramax-400        49c3f6e98f0e4541c699cbfea1b2b555e4b202ccb91f450fae2c9a54d4a5f1f6
  kodak-vision3-500t        d6347c149d6c4f1aac18018e3ea58a453e466baad2b786249fdee61d6ae4ec68
  kodak-vision3-500t-cinema dac87246538e612b6bb63f4995016fd8f3ed2f5fe377eb7014b17feaf60b84d3
)

# Every archived revision: its commit, then the name of its digest table.
REVISIONS=("$LEGACY_COMMIT" LEGACY_DIGESTS "$SCHEMA3_20261206_COMMIT" SCHEMA3_20261206_DIGESTS
           "$SCHEMA3_20261208_COMMIT" SCHEMA3_20261208_DIGESTS)

stamped() {
  [[ -f $STAMP_FILE ]] && grep -qxF "$1" "$STAMP_FILE"
}

folders() {
  local table=$1 id digest
  for id digest in "${(@Pkv)table}"; do
    print -r -- "$ARCHIVE_ROOT/$id/$digest"
  done
}

present() {
  local commit=$1 table=$2 folder
  stamped "$commit" || return 1
  for folder in ${(f)"$(folders "$table")"}; do
    [[ -f "$folder/stock.json" ]] || return 1
  done
  if ! "$PYTHON" scripts/stock-archive.py check ${(f)"$(folders "$table")"} >/dev/null 2>&1; then
    echo "note: the archive of stock commit $commit does not load; baking it again" >&2
    return 1
  fi
  return 0
}

SCRATCH=()
trap 'rm -rf "${SCRATCH[@]}"' EXIT

provision() {
  local commit=$1 table=$2 id digest src dest staging tmp
  if ! git cat-file -e "$commit^{commit}" 2>/dev/null; then
    echo "warning: stock commit $commit unavailable in this checkout; skipping its archive" >&2
    return 0
  fi
  if [[ ! -x $PYTHON ]]; then
    echo "error: $PYTHON is missing; cannot provision stock archives" >&2
    exit 1
  fi
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/argent-stock-archive.XXXXXX")
  SCRATCH+=("$tmp")
  git archive "$commit" bake | tar -x -C "$tmp"
  (cd "$tmp/bake" && "$PYTHON" -m argent_bake bake --all --size 65 --out "$tmp/out")

  mkdir -p "$ARCHIVE_ROOT"
  for id digest in "${(@Pkv)table}"; do
    src="$tmp/out/$id"
    [[ -f "$src/stock.json" ]] || { echo "error: the bake of $commit is missing $id" >&2; exit 1; }
    dest="$ARCHIVE_ROOT/$id/$digest"
    staging="$ARCHIVE_ROOT/.staging-$id-$$"
    rm -rf "$staging"
    mkdir -p "$staging"
    cp "$src/stock.json" "$src"/*.lut3d "$staging/"
    mkdir -p "$ARCHIVE_ROOT/$id"
    rm -rf "$dest"
    mv "$staging" "$dest"
  done
  rm -rf "$tmp"
  if ! "$PYTHON" scripts/stock-archive.py check ${(f)"$(folders "$table")"}; then
    echo "error: the archive of stock commit $commit does not load" >&2
    exit 1
  fi
  stamped "$commit" || print -r -- "$commit" >> "$STAMP_FILE"
}

if [[ ! -x $PYTHON ]]; then
  echo "error: $PYTHON is missing; it checks and provisions the stock archives" >&2
  exit 1
fi
for commit table in "${REVISIONS[@]}"; do
  present "$commit" "$table" || provision "$commit" "$table"
done
