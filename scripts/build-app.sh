#!/bin/zsh
# Builds Argent.app from the SwiftPM ArgentApp target: the binary, its resource bundles,
# App/Info.plist, the icon compiled from App/Argent.icon, the baked stocks, the smart masks' four models
# when build/models holds them, Remove's helper (argent-remove) and its four graphs when build/models holds them, the licence texts
# the two downloads show (the mask models' and Remove's model's), the version from
# the newest v* tag, and a signature with App/Argent.entitlements, so the app runs sandboxed, the helper with
# App/ArgentRemoveHelper.entitlements. The signature is the keychain's Developer ID Application identity when present,
# else "Argent Self-Signed", else ad-hoc (scripts/sign-identity.sh, scripts/sign-app.sh). Notarization runs in
# scripts/build-dmg.sh --notarize, keeping local builds fast and offline.
#
# The stocks are baked with the Python bake tool at 65 cubed into build/stocks, and baked
# again only when bake/ changes. Only the manifests and the binary LUTs go into the bundle;
# the .cube text stays in build/stocks for inspection. The archived revisions go in beside them,
# each its manifest and only the LUTs no bundled stock holds (scripts/stock-archive.py).
# The bake needs .venv with NumPy:
#   python3 -m venv .venv && .venv/bin/pip install numpy
#
#   scripts/build-app.sh            debug build into build/Argent.app
#   scripts/build-app.sh release    optimized build
#   scripts/build-app.sh debug open build, then launch it
set -euo pipefail
cd "$(dirname "$0")/.."

configuration=${1:-debug}

# The build needs Xcode: the Command Line Tools have neither actool, which compiles the icon,
# nor the SwiftUI macro plugin behind @State. Use an installed Xcode when xcode-select points
# at the tools. actool stands in for the whole toolchain here.
if ! xcrun --find actool >/dev/null 2>&1; then
  for xcode in /Applications/Xcode*.app(N); do
    if [[ -x $xcode/Contents/Developer/usr/bin/actool ]]; then
      export DEVELOPER_DIR=$xcode/Contents/Developer
      break
    fi
  done
fi
actool=$(xcrun --find actool 2>/dev/null || true)
if [[ -z $actool ]]; then
  echo "error: Xcode not found; install Xcode 27 or later to build the app" >&2
  exit 1
fi

# Bake the stocks when the bake tool, a profile or a paper has changed.
python=.venv/bin/python
if [[ ! -x $python ]]; then
  echo "error: $python is missing; create it with: python3 -m venv .venv && .venv/bin/pip install numpy" >&2
  exit 1
fi
stamp=$(scripts/stocks-stamp.sh)
if [[ ! -f build/stocks/.stamp || $(<build/stocks/.stamp) != "$stamp" ]]; then
  rm -rf build/stocks
  (cd bake && "../$python" -m argent_bake bake --all --size 65 --out ../build/stocks)
  echo "$stamp" > build/stocks/.stamp
fi

agent_stamp_file=$(mktemp "$PWD/build/agent-stamp.XXXXXX")
trap 'rm -f "$agent_stamp_file"' EXIT
agent_stamp=$(uuidgen)
print -rn -- "$agent_stamp" > "$agent_stamp_file"
swift build -c "$configuration" --product argent-remove
swift build -c "$configuration" --product Argent \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __argent_stamp -Xlinker "$agent_stamp_file"
bin=$(swift build -c "$configuration" --show-bin-path)

app=build/Argent.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin/Argent" "$app/Contents/MacOS/Argent"
# Remove's helper, beside the app's binary: the app starts it as its child when the model is wanted (docs/remove-plan.md, 4.5).
cp "$bin/argent-remove" "$app/Contents/MacOS/argent-remove"
scripts/embed-sparkle.sh "$app" "$bin"
cp App/Info.plist "$app/Contents/Info.plist"
# The version, from the tag (.github/workflows/release.yml): ARGENT_VERSION when set (CI sets it from the v* tag it builds), else
# the highest well-formed vN.N.N[-suffix] tag behind HEAD without its v (a pre-release below its release; a malformed tag is
# passed over), else App/Info.plist's. CFBundleShortVersionString takes its numbers only (0.2.0 of 0.2.0-beta.1); ArgentVersion
# keeps the whole. CFBundleVersion is the commit count, which only grows along main. ArgentChannel is release, nightly or dev
# (ARGENT_CHANNEL, dev by default), and ArgentCommit the commit built; AboutView shows them.
version=${ARGENT_VERSION:-}
if [[ -z $version ]]; then
  for tag in ${(f)"$(git -c versionsort.suffix=- tag --merged HEAD --list 'v[0-9]*' --sort=-version:refname 2>/dev/null)"}; do
    if [[ $tag =~ '^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$' ]]; then
      version=${tag#v}
      break
    fi
  done
fi
[[ -n $version ]] || version=$(plutil -extract CFBundleShortVersionString raw App/Info.plist)
short=${version%%-*}
[[ $short =~ '^[0-9]+(\.[0-9]+){0,2}$' ]] || { echo "error: version $version is not N.N.N, optionally with a -suffix" >&2; exit 1; }
channel=${ARGENT_CHANNEL:-dev}
# Monotonic numeric CFBundleVersion so same-commit promotions strictly increase for Sparkle:
#   dev / nightly:         commit_count * 10
#   vN.N.N-suffix release: commit_count * 10 + 1
#   vN.N.N stable release: commit_count * 10 + 2
# The next commit on main starts at (commit_count + 1) * 10, staying strictly above all three.
if [[ -n ${ARGENT_BUILD_NUMBER:-} ]]; then
  build_number=$ARGENT_BUILD_NUMBER
elif commit_count=$(git rev-list --count HEAD 2>/dev/null); then
  offset=0
  if [[ $channel == release ]]; then
    offset=$([[ $version == *-* ]] && echo 1 || echo 2)
  fi
  build_number=$(( commit_count * 10 + offset ))
else
  build_number=$(plutil -extract CFBundleVersion raw App/Info.plist)
fi
commit=$(git rev-parse --short=7 HEAD 2>/dev/null || echo unknown)
[[ $commit == unknown ]] || git diff --quiet HEAD -- 2>/dev/null || commit+="-dirty"
plist=$app/Contents/Info.plist
plutil -replace CFBundleShortVersionString -string "$short" "$plist"
plutil -replace CFBundleVersion -string "$build_number" "$plist"
plutil -replace ArgentVersion -string "$version" "$plist"
plutil -replace ArgentChannel -string "$channel" "$plist"
plutil -replace ArgentCommit -string "$commit" "$plist"
# Develops to HEIC stay under 2 GB only with malloc's large cache off (docs/M2-shell.md section 10).
[[ $(plutil -extract LSEnvironment.MallocLargeCache raw "$app/Contents/Info.plist") == 0 ]] \
  || { echo "error: Info.plist lacks LSEnvironment MallocLargeCache 0" >&2; exit 1; }
for bundle in "$bin"/*.bundle(N); do
  cp -R "$bundle" "$app/Contents/Resources/"
done
# The icon is an Icon Composer document; actool compiles it into the Liquid Glass asset
# catalog and a flat .icns for older surfaces.
# Whole paths: actool hands its work to an agent that outlives it, and that agent resolves a relative path in the
# folder it was started from, which may be another checkout's (seen 2026-11-10: the icon compiled into a worktree's build).
"$actool" "$PWD/App/Argent.icon" --compile "$PWD/$app/Contents/Resources" --app-icon Argent \
  --platform macosx --minimum-deployment-target 27.0 --target-device mac \
  --output-partial-info-plist "$PWD/build/icon-partial.plist" --errors --warnings --output-format human-readable-text
[[ -f $app/Contents/Resources/Assets.car ]] || { echo "error: actool did not compile App/Argent.icon" >&2; exit 1; }
# Provision released legacy stock revisions outside the disposable build/stocks tree
# so rebakes and clean release checkouts keep every archived revision available.
scripts/archive-legacy-stocks.sh
for stock in build/stocks/*(/N); do
  [[ ${stock:t} == Archive || ${stock:t} == LegacyStocks ]] && continue
  mkdir -p "$app/Contents/Resources/Stocks/${stock:t}"
  cp "$stock"/stock.json "$stock"/*.lut3d "$app/Contents/Resources/Stocks/${stock:t}/"
done
# The archived revisions (StockArchive), each folder its manifest and only the files no bundled stock holds byte for byte:
# Stock.load reads every other asset a revision declares from a bundled stock by its SHA-256 and verifies it, and a
# revision whose LUT a later bake changed keeps its own copy. The check fails the build if any revision would not load.
archive_base="${ARGENT_STOCK_ARCHIVE_DIR:-build/stock-archives}"
for archive_name in Archive LegacyStocks; do
  archive_source=
  if [[ -d "$archive_base/$archive_name" ]]; then
    archive_source="$archive_base/$archive_name"
  elif [[ -d "build/stocks/$archive_name" ]]; then
    archive_source="build/stocks/$archive_name"
  fi
  if [[ -n $archive_source ]]; then
    "$python" scripts/stock-archive.py bundle --stocks "$app/Contents/Resources/Stocks" \
      --source "$archive_source" --into "$app/Contents/Resources/Stocks/$archive_name"
  fi
done
"$python" scripts/stock-archive.py check --stocks "$app/Contents/Resources/Stocks"
# The smart masks' models (docs/masking-plan.md section 7), built once by scripts/convert-da3-sky.zsh, scripts/convert-eomt.zsh,
# scripts/convert-s3od.zsh and scripts/convert-vitmatte.zsh into build/models, never in Git, and cloned here: cp -c shares the
# 1.5 GB of blocks with build/models (2 ms, no new disk), where a copy took 0.25 to 0.45 s a model and its size again. Signing
# seals them (about 3 s more). Without them the app builds and runs: Sky, Subject and Background offer the mask models' download.
models=(da3-sky-sq756-f16 eomt-sq768-f16 s3od-sod-sq1024-f16 vitmatte-s-c1k-sq1024-f16)
missing=()
for model in $models; do
  if [[ -f build/models/$model.aimodel/main.hash && -f build/models/$model.manifest.json ]]; then
    mkdir -p "$app/Contents/Resources/Models"
    cp -c -R build/models/$model.aimodel "$app/Contents/Resources/Models/"
    cp build/models/$model.manifest.json "$app/Contents/Resources/Models/"
  else
    missing+=$model
  fi
done
if [[ -d $app/Contents/Resources/Models && -d build/models/licences ]]; then
  cp -R build/models/licences "$app/Contents/Resources/Models/Licences"
fi
# The mask models' user-facing licence texts, in every build: the licence screen shows them before the user agrees to download them
# (MaskModelsSheet), so they are there in a build without the models too. Internal notes (README.md) and Remove's model's texts stay out of these.
# Reading order lives in scripts/models/mask-licences.txt, outside the conversion recipes' licence-text glob.
rm -rf "$app/Contents/Resources/Model Licences"
mkdir -p "$app/Contents/Resources/Model Licences"
cp scripts/models/mask-licences.txt "$app/Contents/Resources/mask-licences.txt"
mask_licences=("${(@f)$(<scripts/models/mask-licences.txt)}")
for licence in $mask_licences; do
  cp "scripts/models/licences/$licence" "$app/Contents/Resources/Model Licences/$licence"
done
# Remove's model's user-facing licence texts, in every build likewise: its licence screen shows them, the SDXL licence's use restrictions
# among them, before the user agrees to download the model (RemoveModelSheet). Reading order lives in scripts/models/remove-licences.txt.
rm -rf "$app/Contents/Resources/Remove Model Licences"
mkdir -p "$app/Contents/Resources/Remove Model Licences"
cp scripts/models/remove-licences.txt "$app/Contents/Resources/remove-licences.txt"
remove_licences=("${(@f)$(<scripts/models/remove-licences.txt)}")
for licence in $remove_licences; do
  cp "scripts/models/licences/$licence" "$app/Contents/Resources/Remove Model Licences/$licence"
done
if (( ${#missing} )); then
  echo "note: not in build/models: ${(j:, :)missing}. The app builds; Sky, Subject and Background offer the mask models' download." >&2
  echo "      Build the models with scripts/convert-da3-sky.zsh, scripts/convert-eomt.zsh, scripts/convert-s3od.zsh and scripts/convert-vitmatte.zsh (scripts/README.md)." >&2
fi
# Remove's four graphs and the prompt's fixed states (docs/remove-plan.md, 4.5), built once by scripts/convert-objectclear.zsh into
# build/models and cloned here as the mask models are: 5.9 GB shared with build/models, no new disk. All or none: without them the
# helper runs the downloaded model when there is one (RemoveModelPack), and Remove offers that download when there is not.
remove_graphs=(objectclear-object-encoder objectclear-vae-encoder objectclear-unet objectclear-vae-decoder)
remove_whole=1
for graph in $remove_graphs; do
  [[ -f build/models/$graph.aimodel/main.hash && -f build/models/$graph.manifest.json ]] || remove_whole=0
done
[[ -f build/models/objectclear-text-states.f16 && -f build/models/objectclear-text-states.json ]] || remove_whole=0
if (( remove_whole )); then
  mkdir -p "$app/Contents/Resources/Models"
  for graph in $remove_graphs; do
    cp -c -R build/models/$graph.aimodel "$app/Contents/Resources/Models/"
    cp build/models/$graph.manifest.json "$app/Contents/Resources/Models/"
  done
  cp build/models/objectclear-text-states.f16 build/models/objectclear-text-states.json "$app/Contents/Resources/Models/"
else
  echo "note: Remove's graphs are not all in build/models (scripts/convert-objectclear.zsh makes them). The app builds, and Remove offers its model's download." >&2
  echo "      Build them with scripts/convert-objectclear.zsh." >&2
fi
# Sign inside-out (helper, any embedded frameworks, then the app bundle) with the resolved identity.
identity=$(scripts/sign-identity.sh)
scripts/sign-app.sh "$app" "$identity"
"$python" scripts/agent-gates/host-standins/check-bundle.py "$app"
[[ $identity == - ]] && signed_by="ad-hoc" || signed_by="signed by $identity"
echo "built $app ($configuration, $version $channel, build $build_number, $commit, $signed_by)"

if [[ ${2:-} == open ]]; then
  open "$app"
fi
