#!/bin/sh
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
manifest=${ARGENT_SAMPLES_MANIFEST:-$root/scripts/samples.manifest}
dir=${ARGENT_SAMPLES_DIR:-$root/samples}
protocols=${ARGENT_SAMPLES_PROTOCOLS:-=https}
attempts=3

case "${1:-}" in
  "") mode=fetch ;;
  --check) mode=check ;;
  *) echo "usage: $0 [--check]" >&2; exit 2 ;;
esac
[ -f "$manifest" ] || { echo "error: no manifest at $manifest" >&2; exit 1; }

entries=$(awk '
  function reject(message) {
    print "error: " message " in " FILENAME ":" FNR > "/dev/stderr"
    failed = 1
    exit 1
  }
  /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
  {
    if (NF != 4 || length($1) != 64 || $1 ~ /[^0-9a-f]/ || $2 !~ /^[0-9]+$/ \
        || $3 !~ /^[A-Za-z0-9][A-Za-z0-9_.-]*$/ \
        || $4 !~ /^[A-Za-z][A-Za-z0-9+.-]*:\/\//) {
      reject("malformed manifest line for \047" $3 "\047")
    }
    if (seen[tolower($3)]++) reject("duplicate manifest filename \047" $3 "\047")
    print $1, $2, $3, $4
    count++
  }
  END {
    if (!failed && !count) {
      print "error: " FILENAME " lists no files" > "/dev/stderr"
      exit 1
    }
  }
' "$manifest") || exit 1

size_of() { wc -c < "$1" | tr -d ' '; }
sha_of() { shasum -a 256 "$1" | awk '{ print $1 }'; }

problem() {
  if [ ! -f "$1" ]; then echo "missing"; return; fi
  have=$(size_of "$1")
  if [ "$have" != "$2" ]; then echo "size $have, want $2"; return; fi
  digest=$(sha_of "$1")
  [ "$digest" = "$3" ] || echo "SHA-256 $digest, want $3"
}

download() {
  url=$1 part=$2 size=$3 sha=$4 n=1
  while :; do
    before=0
    if [ -f "$part" ]; then
      before=$(size_of "$part")
      if [ "$before" -gt "$size" ]; then rm -f "$part"; before=0; fi
    fi
    if [ "$before" -lt "$size" ]; then
      [ "$before" -gt 0 ] && echo "resume  $(basename "$part") from byte $before"
      curl -fSL --silent --show-error --proto "$protocols" --proto-redir "$protocols" \
        --connect-timeout 30 --retry 2 --retry-delay 3 -C - -o "$part" "$url" || true
    fi
    why=$(problem "$part" "$size" "$sha")
    [ -z "$why" ] && return 0
    if [ "$n" -ge "$attempts" ]; then
      echo "error: $url: after $n attempts: $why" >&2
      [ -f "$part" ] && [ "$(size_of "$part")" -ge "$size" ] && rm -f "$part"
      return 1
    fi
    after=0
    [ -f "$part" ] && after=$(size_of "$part")
    if [ "$after" -ge "$size" ] || [ "$after" -le "$before" ]; then rm -f "$part"; fi
    echo "retry   $(basename "$part"): $why"
    n=$((n + 1))
  done
}

[ "$mode" = check ] || mkdir -p "$dir"
failed=0 count=0
exec 3<<EOF
$entries
EOF
while read -r sha size name url <&3; do
  count=$((count + 1))
  dest=$dir/$name
  why=$(problem "$dest" "$size" "$sha")
  if [ -z "$why" ]; then
    echo "ok      $name"
    continue
  fi
  if [ "$mode" = check ]; then
    echo "BAD     $name: $why" >&2
    failed=$((failed + 1))
    continue
  fi
  echo "fetch   $name ($why)"
  mkdir -p "$dir/.incoming"
  if download "$url" "$dir/.incoming/$name" "$size" "$sha"; then
    mv -f "$dir/.incoming/$name" "$dest"
    echo "fetched $name"
  else
    failed=$((failed + 1))
  fi
done
exec 3<&-
[ "$mode" = check ] || rmdir "$dir/.incoming" 2>/dev/null || true

if [ "$failed" -gt 0 ]; then
  if [ "$mode" = check ]; then
    echo "error: $failed of $count sample files missing or wrong in $dir; run scripts/fetch-samples.sh" >&2
  else
    echo "error: $failed of $count sample files could not be fetched and verified into $dir" >&2
  fi
  exit 1
fi
echo "verified $count sample files in $dir against $(basename "$manifest")"
