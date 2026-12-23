#!/bin/zsh
# bench.zsh build DIR                       the tools of this checkout, optimised, copied to DIR
# bench.zsh ab SECTION BASE NEW [ROUNDS]    base and new turn about, alone on the machine, then compared. SECTION is
#                                           masks, render, snap, crop or helper; BASE and NEW are folders `build` made
# bench.zsh one SECTION DIR                 one run of one build, its numbers printed
# The models are read from $ARGENT_READY_MODELS, else ~/Library/Caches/argent-perf/models.
set -euo pipefail
here=${0:A:h} root=${0:A:h:h:h:h}
cd $root
if [[ $(xcode-select -p) == */CommandLineTools && -z ${DEVELOPER_DIR:-} ]]; then
  for xcode in /Applications/Xcode*.app(N); do export DEVELOPER_DIR=$xcode/Contents/Developer; break; done
fi
store=${ARGENT_READY_STORE:-$HOME/Library/Caches/argent-perf}
models=${ARGENT_READY_MODELS:-$store/models}
raw=$root/samples/ILCE-7M4_DSC06674_FullFrame-LossLess-Compressed-Large.ARW
# The one sample the Subject models select something on, so a click runs all three of them.
[[ ${2:-} == masks || ${1:-} == masks ]] && raw=$root/samples/ILCE-7M4_DSC06673_FullFrame-Raw-Uncompressed.ARW

run_one() { # SECTION DIR OUT
  local args=(ready $1 --raw $raw --out $3)
  case $1 in
    masks) args+=(--models $models) ;;
    render) args+=(--stock $root/build/stocks/kodak-portra-400) ;;
    snap|crop) ;;
    helper) mkdir -p $store/helper; args+=(--models $models --helper $2/argent-remove --root $store/helper) ;;
    *) print -u2 "no section $1"; exit 64 ;;
  esac
  $2/argent-spike $args
}

quiet() { # other sessions' compilers are not ours to stop, so wait for them, and say so if they stay
  local n
  for n in {1..60}; do pgrep -q 'swift-frontend|clang' || return 0; sleep 1; done
  print -u2 'warning: a compiler of another session is still running; these numbers are noisy'
}

case ${1:-} in
  build)
    out=${2:?where to put the tools}
    for product in argent-spike argent-remove; do
      $here/turn.zsh shared swift build -c release --product $product 2>&1 | grep -E 'error|warning: unre|Compiling|Build' | tail -3
      (( pipestatus[1] == 0 )) || exit 1
    done
    bin=$(swift build -c release --show-bin-path)
    mkdir -p $out
    cp $bin/argent-spike $bin/argent-remove $out/
    for bundle in $bin/*.bundle(N); do rm -rf $out/$bundle:t; cp -R $bundle $out/; done
    print "built $out" ;;
  ab)
    exec $here/turn.zsh alone $0:A ab-alone "$@[2,-1]" ;;
  one)
    exec $here/turn.zsh alone $0:A one-alone "$@[2,-1]" ;;
  one-alone)
    quiet; out=$(mktemp -t argent-ready); run_one $2 $3:A $out; python3 $here/compare.py show $out ;;
  ab-alone)
    section=$2 base=$3:A new=$4:A rounds=${5:-1}
    [[ $section == helper || -n ${5:-} ]] || rounds=2
    quiet
    # Every file either side reads, read once: else the first to run pays for the disk and the second does not.
    cat $raw $base/argent-* $new/argent-* >/dev/null
    [[ $section == (masks|helper) ]] && cat $models/*.aimodel/*(.) >/dev/null
    work=$(mktemp -d -t argent-ready)
    for round in {1..$rounds}; do
      # Turn about, and the order turned each round, so neither side always runs on the warmer machine.
      if (( round % 2 )); then run_one $section $base $work/base-$round.json; run_one $section $new $work/new-$round.json
      else run_one $section $new $work/new-$round.json; run_one $section $base $work/base-$round.json; fi
    done
    python3 $here/compare.py ab $work ;;
  *) sed -n '2,8s/^# \{0,1\}//p' $0; exit 64 ;;
esac
