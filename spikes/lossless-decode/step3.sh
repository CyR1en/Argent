#!/bin/zsh
cd "$(dirname "$0")"
S=../../samples
L=$S/ILCE-7M4_DSC06674_FullFrame-LossLess-Compressed-Large.ARW
U=$S/ILCE-7M4_DSC06673_FullFrame-Raw-Uncompressed.ARW
PY=../../.venv/bin/python
: > step3.jsonl
for cfg in "L-unpack|$L|--unpack-only" "L-proc|$L|--qual 0" "U-unpack|$U|--unpack-only"; do
  name=${cfg%%|*}; rest=${cfg#*|}; file=${rest%%|*}; args=${rest#*|}
  for N in 1 2 4 8 10; do
    echo -n "{\"cfg\":\"$name\",\"res\":" >> step3.jsonl
    $PY parallel.py ./lrbench "$file" $N ${=args} --iters 5 --warmup 1 --tag "$name-N$N" | tr -d '\n' >> step3.jsonl
    echo "}" >> step3.jsonl
    sleep 2
  done
done
echo DONE >> step3.jsonl
