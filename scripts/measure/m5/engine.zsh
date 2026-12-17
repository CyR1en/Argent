#!/bin/zsh
set -uo pipefail
cd "$(dirname "$0")/../../.."
repo=$PWD

evidence=${1:?usage: engine.zsh EVIDENCE}
mkdir -p $evidence/raw
evidence=${evidence:A}
frames=${FRAMES:-340} repeats=${REPEATS:-20}
rolls=(${=ROLLS:-lossless-l gate}) formats=(${=FORMATS:-0 1 2}) targets=(${=TARGETS:-t4 t5 t8})
scratch=${SCRATCH:-/tmp/argent-m5-engine-build}
rolls_dir=${ROLLS_DIR:-$evidence/rolls}
decoder=${DECODER:-}
summary_only=${SUMMARY_ONLY:-}
reference=${T8_REFERENCE:-$HOME/Documents/ArgentResearch/output-references/fixed-arw-raw9}
lock_held=${ARGENT_LOCK_HELD:-}
for name in ${(k)parameters[(I)ARGENT_*]}; do unset $name; done

if [[ $(xcode-select -p) == */CommandLineTools && -z ${DEVELOPER_DIR:-} ]]; then
  for xcode in /Applications/Xcode*.app(N); do export DEVELOPER_DIR=$xcode/Contents/Developer; break; done
fi
if [[ -z $summary_only ]]; then
  stamp=$(scripts/stocks-stamp.sh)
  [[ -f build/stocks/.stamp && $(<build/stocks/.stamp) == $stamp ]] \
    || { print -u2 "error: build/stocks is missing or baked from another bake/; run scripts/build-app.sh first"; exit 1 }
  scripts/fetch-samples.sh --check > /dev/null || { print -u2 "error: samples/ does not match the manifest"; exit 1 }
fi
app_env=(MallocLargeCache=$(plutil -extract LSEnvironment.MallocLargeCache raw App/Info.plist))
corpus=references/corpus/photographyblog-a7iv
lossless=samples/ILCE-7M4_DSC06674_FullFrame-LossLess-Compressed-Large.ARW

[[ -n $summary_only ]] || {
  print "commit $(git rev-parse HEAD)$([[ -n $(git status --porcelain -- Sources Tests Package.swift) ]] && print ' (uncommitted changes)')"
  print "machine $(sysctl -n machdep.cpu.brand_string), $(( $(sysctl -n hw.memsize) >> 30 )) GB, macOS $(sw_vers -productVersion) ($(sw_vers -buildVersion))"
  print "toolchain $(swift --version 2>&1 | head -1)"
  print "started $(date '+%Y-%m-%d %H:%M:%S %Z'), frames $frames, repeats $repeats, rolls $rolls, formats $formats"
  print "environment $app_env${decoder:+ ARGENT_DECODER=$decoder}, rolls in $rolls_dir"
  print "stocks $stamp"
} > $evidence/build.txt

flags=(-c release -Xswiftc -enable-testing --scratch-path $scratch)
if [[ -z ${SKIP_BUILD:-} && -z $summary_only ]]; then
  print "== build, $(date '+%H:%M:%S')"
  swift build $flags --build-tests > $evidence/raw/build.log 2>&1 || { print -u2 "error: build failed, see raw/build.log"; exit 1 }
fi

make_roll() {
  local name=$1 dir=$rolls_dir/$1 i=0; shift
  local sources=($@)
  if [[ -d $dir ]] && (( $(ls $dir | wc -l) == frames )); then return; fi
  rm -rf $dir; mkdir -p $dir
  while (( i < frames )); do
    local file=${sources[$(( i % $#sources + 1 ))]}
    cp -c $file $dir/$(printf '%04d' $(( i + 1 )))-${file:t}
    (( i++ ))
  done
}

iso_copies() {
  local dir=$1; shift
  mkdir -p $dir
  python3 -I - $dir $@ <<'PY'
import os, struct, sys
out, files = sys.argv[1], sys.argv[2:]
for iso in (1600, 2000, 2500, 3200, 4000, 5000, 6400):
    for path in files:
        data = bytearray(open(path, 'rb').read())
        u16 = lambda o: struct.unpack_from('<H', data, o)[0]
        u32 = lambda o: struct.unpack_from('<I', data, o)[0]
        entry = lambda ifd, tag: next((ifd + 2 + 12 * i for i in range(u16(ifd)) if u16(ifd + 2 + 12 * i) == tag), None)
        exif = u32(entry(u32(4), 0x8769) + 8)
        e = entry(exif, 0x8827)
        if e is not None and u16(e + 2) == 3: struct.pack_into('<H', data, e + 8, iso)
        e = entry(exif, 0x8832)
        if e is not None and u16(e + 2) == 4: struct.pack_into('<I', data, e + 8, iso)
        name = os.path.basename(path).replace('.ARW', '-ISO%05d.ARW' % iso)
        open(os.path.join(out, name), 'wb').write(data)
PY
}

a7iv_copies() {
  local dir=$1; shift
  mkdir -p $dir
  python3 -I - $dir $@ <<'PY'
import os, struct, sys
out, files = sys.argv[1], sys.argv[2:]
name = b'ILCE-7M4'
for path in files:
    data = bytearray(open(path, 'rb').read())
    u16 = lambda o: struct.unpack_from('<H', data, o)[0]
    u32 = lambda o: struct.unpack_from('<I', data, o)[0]
    ifd0 = u32(4)
    e = next(ifd0 + 2 + 12 * i for i in range(u16(ifd0)) if u16(ifd0 + 2 + 12 * i) == 0x0110)
    count = u32(e + 4)
    at = e + 8 if count <= 4 else u32(e + 8)
    if data[at:at + count].rstrip(b'\0') != name:
        assert u16(e + 2) == 2 and len(name) < count
        data[at:at + count] = name + b'\0' * (count - len(name))
    open(os.path.join(out, os.path.basename(path)), 'wb').write(data)
PY
}

run() {
  local log=$evidence/raw/$1.log; shift
  local env=()
  while [[ $1 != -- ]]; do env+=($1); shift; done; shift
  print "== $log:t:r, $(date '+%H:%M:%S')"
  env ARGENT_MEASURE=1 $app_env ${decoder:+ARGENT_DECODER=$decoder} $env swift test $flags --skip-build --filter "PerformanceTargetMeasureTests/$1" > $log 2>&1
  local code=$?
  print $code > ${log:r}.exit
  grep -E '^MEASURE' $log
  (( code == 0 )) || print "   (exit $code, see raw/$log:t)"
  return $code
}
first() { grep -E '^MEASURE' $evidence/raw/$1.log 2>/dev/null | sed -nE "s/.*$2.*/\\1/p" | head -1 | grep . || print '?' }
decoders="; ((RAW 9's route|the decoder switch|Apple's decoder only)[^;]*);"
under() { [[ $1 != '?' ]] && (( $1 < $2 )) && print within || print MISSED }
t4_target=2400 t5_target=0.45
over() { [[ $1 != '?' ]] && (( $1 >= $2 )) && print within || print MISSED }
exited() {
  local file=$evidence/raw/$1
  if [[ -f $file.exit ]]; then print -r -- "$(<$file.exit)"
  elif tail -1 $file.log 2>/dev/null | grep -q '^. Test run with .* passed'; then print 0
  else print '?'; fi
}
failing() { local log code; for log; do code=$(exited $log); [[ $code == 0 ]] || print -rn -- "; $log exited $code"; done }
passed() { [[ -z $(failing $@) ]] }
failed() { first $1 ': [0-9]+ written, ([0-9]+) failed' }

[[ -n $lock_held || -n $summary_only ]] || {
  EVIDENCE=$evidence source scripts/measure/develop-memory/lib.zsh
  lock_acquire
  trap lock_release EXIT
}

if [[ -z $summary_only ]] && (( ${targets[(I)t4]} )); then
  run t4 ARGENT_REPEATS=$repeats -- singleFrame
fi

if [[ -z $summary_only ]] && (( ${targets[(I)t5]} )); then
  for roll in $rolls; do
    case $roll in
      lossless-l) make_roll $roll $repo/$lossless ;;
      gate) make_roll $roll $repo/samples/*.ARW(N) $repo/$corpus/*.arw(N) ;;
      uncompressed) make_roll $roll $repo/samples/ILCE-7M4_DSC06673_FullFrame-Raw-Uncompressed.ARW ;;
      high-iso)
        [[ -d $rolls_dir/.high-iso-sources ]] || iso_copies $rolls_dir/.high-iso-sources $repo/$lossless \
          $repo/samples/ILCE-7M4_DSC06673_FullFrame-Raw-Uncompressed.ARW
        make_roll $roll $rolls_dir/.high-iso-sources/*.ARW(N) ;;
      owner)
        [[ -d $rolls_dir/.owner-sources ]] || a7iv_copies $rolls_dir/.owner-sources $repo/$corpus/*.arw(N)
        make_roll $roll $repo/samples/*.ARW(N) $rolls_dir/.owner-sources/*.arw(N) ;;
      *) print -u2 "unknown roll $roll"; continue ;;
    esac
    for format in $formats; do
      run t5-$roll-$format ARGENT_ROLL=$rolls_dir/$roll ARGENT_FORMAT=$format -- roll
    done
  done
fi

if [[ -z $summary_only ]] && (( ${targets[(I)t8]} )); then
  mkdir -p $reference
  rm -f $evidence/raw/t8-record.(log|exit)(N) $evidence/raw/t8-reference-build.txt
  if [[ -z $(print $reference/*.tif(N)) ]]; then
    run t8-record ARGENT_OUTPUT_REFERENCE=$reference ARGENT_RECORD=1 -- outputStability \
      && { sed -n '1,3p' $evidence/build.txt; print "recorded $(date '+%Y-%m-%d %H:%M:%S %Z')" } > $reference/build.txt
  fi
  run t8 ARGENT_OUTPUT_REFERENCE=$reference -- outputStability
  cp $reference/build.txt $evidence/raw/t8-reference-build.txt 2>/dev/null
fi

summary=()
if (( ${targets[(I)t4]} )); then
  median=$(first t4 'T4 .*: median ([0-9.]+) ms')
  summary+=("T4 one frame to full-size JPEG: median $median ms over $repeats develops (target under $t4_target ms, $(passed t4 && under $median $t4_target || print MISSED)$(failing t4)); $(first t4 "$decoders")")
fi

if (( ${targets[(I)t5]} )); then
  for roll in $rolls; do
    log=t5-$roll-0
    fps=$(first $log '; ([0-9.]+) frames a second overall') failed=$(failed $log)
    summary+=("T5 $roll, $frames frames to full-size JPEG: $fps frames a second overall, $failed failed (target $t5_target, $(passed $log && [[ $failed == 0 ]] && over $fps $t5_target || print MISSED)$(failing $log)); after the raws' check $(first $log ', ([0-9.]+) after the raws'), first to last written $(first $log ', ([0-9.]+) first to last'), slowest 30 frames $(first $log ', ([0-9.]+) over the slowest'); $(first $log 'over the slowest [0-9]+; ([^;]*);'); $(first $log "$decoders")")
  done
  for roll in $rolls; do
    peaks=() worst=0 whole=1 logs=() names=(JPEG HEIC 16-bit-TIFF)
    for format in $formats; do
      log=t5-$roll-$format
      logs+=($log)
      peak=$(first $log 'T6 .*peak ([0-9]+) MB')
      peaks+=("${names[format + 1]} $peak MB")
      if [[ $peak == '?' ]]; then whole=0; elif (( peak > worst )); then worst=$peak; fi
      [[ $(failed $log) == 0 ]] || { whole=0; peaks[-1]+=" ($(failed $log) failed)" }
    done
    summary+=("T6 $roll develop peak footprint: ${(j:, :)peaks} (target under 2000 MB, $( (( whole )) && passed $logs && under $worst 2000 || print MISSED)$(failing $logs)); test process alone, no sheet or frame view")
  done
fi

if (( ${targets[(I)t8]} )); then
  logs=(t8) note=""
  [[ -f $evidence/raw/t8-record.log ]] && { logs=(t8-record t8) note="; references recorded now by this build, so run to run only" }
  de=$(first t8 "worst frame's mean dE2000 ([0-9.]+)")
  incomplete=$(first t8 "dE2000 [0-9.]+ .*(INCOMPLETE [0-9]+.[0-9]+)")
  summary+=("T8 output stability, five CC0 samples to 16-bit TIFF: worst frame's mean dE2000 $de$([[ $incomplete != '?' ]] && print " of the frames compared, $incomplete") (target under 0.5, $(passed $logs && [[ $incomplete == '?' ]] && under $de 0.5 || print MISSED)$(failing $logs)); largest pixel $(grep -E '^MEASURE T8 .*\.tif:' $evidence/raw/t8.log 2>/dev/null | sed -nE 's/.*max ([0-9.]+),.*/\1/p' | sort -n | tail -1); against $(head -1 $evidence/raw/t8-reference-build.txt 2>/dev/null || print 'no recorded build')$note")
fi

print -l $summary | tee $evidence/summary.txt
print "== done, $(date '+%H:%M:%S')"
