#!/bin/zsh
# A conversion is not byte-deterministic (random symbol suffixes in the last ~16 KB of main.mlirb); what it computes is, and the canary output hash checks it.
set -euo pipefail
zmodload zsh/datetime
here=${0:A:h}
recipe=$here/models
out=${1:-$here/../build/models}; mkdir -p "$out"; out=${out:A}
work=${MODELS_WORK:-$out/.work}; mkdir -p "$work"; work=${work:A}
venv=$work/venv
name=s3od-sod-sq1024-f16
RECIPE_ID=s3od-sod-dinov3b-sq1024-f16-masks3-iou-1

PYTHON=${MODELS_PYTHON:-/opt/homebrew/opt/python@3.14/bin/python3.14}
WEIGHTS_URL=https://huggingface.co/okupyn/s3od-sod/resolve/3752fc7f037c4ef91bc8dc6572d6346151d2add8/s3od.pt
WEIGHTS_SHA256=28eed1614e4831ac1fda96e2b97ce79c321b8f97ca6db42c0dcc3b3d617df434
STREAM_SCALE=0.125
CANARY_INPUT_SHA256=90987b7fd86b98640b4ee05149ee70fb04a519f341fb925a499aa1173a7535b6
CANARY_SHA256=03338301a77595a7cc5a5e7f4bd4ed230d9c958432adfb0da696c1a4cc59614a

fail() { print -u2 "error: $*"; exit 1 }
sha() { shasum -a 256 "$1" | cut -d' ' -f1 }
fetch() {
  if [[ -f $2 && $(sha "$2") == $3 ]]; then return; fi
  rm -f "$2"; curl -L --fail --retry 3 -sS -o "$2" "$1"
  [[ $(sha "$2") == $3 ]] || fail "$2 does not match its pinned SHA-256 $3"
}

[[ $(uname -s) == Darwin && $(uname -m) == arm64 ]] || fail "needs macOS on Apple silicon (the lock has macOS arm64 wheels)"
[[ -x $PYTHON ]] || fail "no $PYTHON (brew install python@3.14)"
[[ $($PYTHON -I -c 'import sys; print("%d.%d" % sys.version_info[:2])') == 3.14 ]] || fail "$PYTHON is not Python 3.14"
if [[ -d $out/$name.aimodel && ${FORCE:-0} != 1 ]]; then print "$out/$name.aimodel exists (FORCE=1 rebuilds)"; exit 0; fi

if [[ ! -x $venv/bin/python ]]; then $PYTHON -m venv "$venv"; fi
"$venv/bin/python" -I -m pip install -q --disable-pip-version-check --require-hashes --no-deps -r "$recipe/requirements.lock"
"$venv/bin/python" -I -m pip check

mkdir -p "$work/downloads/s3od-sod"
fetch "$WEIGHTS_URL" "$work/downloads/s3od-sod/s3od.pt" $WEIGHTS_SHA256

tmp=$out/.$name.tmp.aimodel
t0=$EPOCHREALTIME
(cd "$work" && env -i HOME=$HOME PATH=/usr/bin:/bin SWIFT_DETERMINISTIC_HASHING=1 \
  "$venv/bin/python" -I -B "$recipe/convert_s3od.py" --weights "$work/downloads/s3od-sod/s3od.pt" --out "$tmp" --dtype float16 --attn same --stream-scale $STREAM_SCALE)
t1=$EPOCHREALTIME
mlirb=$tmp/main.mlirb
msha=$(sha "$mlirb")
[[ $msha == $(xxd -p -c 64 "$tmp/main.hash") ]] || fail "main.hash is not main.mlirb's SHA-256"

canary_out=$(cd "$work" && env -i HOME=$HOME PATH=/usr/bin:/bin USE_OS_COREAI=1 \
  "$venv/bin/python" -I -B "$recipe/canary_s3od.py" --model "$tmp" --picture "$recipe/canary-DSC06673.png" 2>/dev/null)
canary_input=${${(M)${(f)canary_out}:#INPUT *}#INPUT }
canary=${${(M)${(f)canary_out}:#CANARY *}#CANARY }
[[ $canary_input == $CANARY_INPUT_SHA256 ]] || fail "canary input $canary_input is not the pinned $CANARY_INPUT_SHA256"
[[ $canary == $CANARY_SHA256 ]] || fail "canary output hash $canary is not the pinned $CANARY_SHA256: this model computes something else"
rm -rf "$out/$name.aimodel"
mv "$tmp" "$out/$name.aimodel"

mkdir -p "$out/licences"
cp "$recipe"/licences/*(.) "$out/licences/"
"$venv/bin/python" -I - "$out/$name.manifest.json" "$RECIPE_ID" "$msha" "$(stat -f %z "$out/$name.aimodel/main.mlirb")" "$(du -sk "$out/$name.aimodel" | cut -f1)" \
  "$(sha "$recipe/requirements.lock")" "$(sha "$recipe/convert_s3od.py")" "$(sha "$recipe/s3od_port.py")" "$WEIGHTS_SHA256" "$canary_input" "$canary" "$STREAM_SCALE" \
  "$(printf '%.1f' $((t1 - t0)))" "$(sw_vers -buildVersion)" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" <<'PY'
import json, sys
(path, rid, sha, size, kb, lock, conv, port, w, cin, cout, scale, secs, build, when) = sys.argv[1:]
json.dump({"recipe id": rid, "weights sha256": w, "canary input sha256": cin, "canary output sha256": cout, "main.mlirb sha256": sha, "main.mlirb bytes": int(size), "bundle KiB": int(kb),
           "requirements.lock sha256": lock, "convert_s3od.py sha256": conv, "s3od_port.py sha256": port, "stream scale": float(scale), "conversion seconds": float(secs),
           "converted on macOS build": build, "converted at": when,
           "note": "not byte-deterministic: random symbol suffixes in the last ~16 KB of main.mlirb; the numbers computed are identical across conversions (the canary hash)"},
          open(path, "w"), indent=1)
PY
print "built $out/$name.aimodel  ($(stat -f %z "$out/$name.aimodel/main.mlirb") bytes in main.mlirb, sha256 $msha, canary $canary, conversion $(printf '%.1f' $((t1 - t0))) s)"
