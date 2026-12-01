#!/bin/zsh
# Remove's model as one download (RemoveModelPack): ObjectClear's four graphs, their manifests and the prompt's fixed states from build/models, with their
# user-facing licence texts (scripts/models/licences, those scripts/models/remove-licences.txt names), in one reproducible Apple Archive, LZFSE-compressed,
# cut into parts of 1.9 GB: a GitHub release takes no file of 2 GiB or more, and the UNet alone is 5.1 GB. Joined end to end the parts are the archive
# again, which is how the app reads them. Prints each part's size and SHA-256; with PIN=1 it also writes them into
# Sources/ArgentRoll/RemoveModelPackPins.swift, so the build that installs the pack names these very files.
#
#   scripts/build-remove-model.zsh            build/argent-remove-model-<version>.aar.part1, .part2, ...
#   PIN=1 scripts/build-remove-model.zsh      the same, and pin them
#
# Then upload the parts, unchanged, as the assets of one release under the tag remove-model-<version> (RemoveModelPack.current's URLs). An earlier
# version's release stays: the builds that pin it still download it. Before the parts go to anyone else, read scripts/models/licences/README.md: the
# pack is offered free and non-commercially only, with its licences and the SDXL licence's use restrictions shown before download.
set -euo pipefail
# A relative MODELS_DIR is the caller's, so it is made absolute before the script moves to the repository.
models_dir=${MODELS_DIR:+${MODELS_DIR:A}}
cd "${0:A:h}/.."
models_dir=${models_dir:-build/models}
version=1
# RemoveModelPack.partLimit: under the 2 GiB of a release asset, with room to spare.
part_bytes=1900000000
graphs=(objectclear-object-encoder objectclear-vae-encoder objectclear-unet objectclear-vae-decoder)
states=(objectclear-text-states.f16 objectclear-text-states.json)
licences=("${(@f)$(<scripts/models/remove-licences.txt)}")
out=build/argent-remove-model-$version.aar
stage=build/.remove-model-$version

cleanup() { rm -rf "$stage" "$out" "$out".cut.*(N); }
trap cleanup EXIT

for graph in $graphs; do
  [[ -f $models_dir/$graph.aimodel/main.hash && -f $models_dir/$graph.manifest.json ]] || { echo "error: $models_dir/$graph is missing; build it with scripts/convert-objectclear.zsh" >&2; exit 1 }
  [[ $(shasum -a 256 "$models_dir/$graph.aimodel/main.mlirb" | cut -d' ' -f1) == $(xxd -p -c 64 "$models_dir/$graph.aimodel/main.hash") ]] || { echo "error: $graph's main.mlirb is not its main.hash" >&2; exit 1 }
done
for file in $states; do
  [[ -f $models_dir/$file ]] || { echo "error: $models_dir/$file is missing; build it with scripts/convert-objectclear.zsh" >&2; exit 1 }
done
for licence in $licences; do
  [[ -f scripts/models/licences/$licence ]] || { echo "error: scripts/models/licences/$licence is missing" >&2; exit 1 }
done

rm -rf "$stage"
mkdir -p "$stage/Remove Licences"
for graph in $graphs; do
  # A clone fails across volumes; what it left is cleared before the plain copy.
  cp -c -R "$models_dir/$graph.aimodel" "$stage/" 2>/dev/null || { rm -rf "$stage/$graph.aimodel"; cp -R "$models_dir/$graph.aimodel" "$stage/" }
  cp "$models_dir/$graph.manifest.json" "$stage/"
done
for file in $states; do
  cp "$models_dir/$file" "$stage/"
done
for licence in $licences; do
  cp "scripts/models/licences/$licence" "$stage/Remove Licences/$licence"
done
find "$stage" -name .DS_Store -delete
# The modes are in the archive too: the same under any umask.
chmod -R u=rwX,go=rX "$stage"

# Strip host- and time-varying metadata fields so rebuilding from the same model produces a byte-identical archive, and so the same parts.
rm -f "$out" "$out".part*(N) "$out".cut.*(N)
aa archive -d "$stage" -o "$out" -a lzfse -exclude-field uid,gid,flg,mtm,btm,ctm,xat,acl -exclude-name .DS_Store
installed=$(du -sk "$stage" | cut -f1)
installed_bytes=$((installed * 1024))
total=$(stat -f %z "$out")

# Cut in order: split names its pieces aa, ab, ..., which sort as they were cut.
split -b $part_bytes "$out" "$out.cut."
pieces=("$out".cut.*(N))
(( ${#pieces} )) || { echo "error: the archive could not be cut" >&2; exit 1 }
sizes=() shas=() sum=0
for (( i = 1; i <= ${#pieces}; i++ )); do
  part=$out.part$i
  mv "${pieces[i]}" "$part"
  bytes=$(stat -f %z "$part")
  sha=$(shasum -a 256 "$part" | cut -d' ' -f1)
  [[ $bytes =~ ^[0-9]+$ && $sha =~ ^[0-9a-f]{64}$ ]] || { echo "error: unexpected part metadata ($bytes, $sha)" >&2; exit 1 }
  (( bytes > 0 && bytes <= part_bytes )) || { echo "error: $part is $bytes bytes" >&2; exit 1 }
  sizes+=$bytes; shas+=$sha; sum=$((sum + bytes))
  echo "built $part: $bytes bytes, sha256 $sha"
done
(( sum == total )) || { echo "error: the parts are $sum bytes together, and the archive $total" >&2; exit 1 }
[[ $installed_bytes =~ ^[0-9]+$ ]] || { echo "error: unexpected unpacked size ($installed_bytes)" >&2; exit 1 }
echo "${#sizes} parts, $total bytes together, $installed_bytes bytes unpacked"
if [[ ${PIN:-0} == 1 ]]; then
  pins=Sources/ArgentRoll/RemoveModelPackPins.swift
  {
    cat <<EOF
/// Remove's model's archive this build installs (\`RemoveModelPack.current\`), as the parts it is uploaded in. Written by
/// \`PIN=1 scripts/build-remove-model.zsh\`; the files the owner uploads to the release are the ones these name.
enum RemoveModelPackPins {
    static let parts: [(bytes: Int64, sha256: String)] = [
EOF
    for (( i = 1; i <= ${#sizes}; i++ )); do
      echo "        (bytes: ${sizes[i]}, sha256: \"${shas[i]}\"),"
    done
    cat <<EOF
    ]
    static let installedBytes: Int64 = $installed_bytes
}
EOF
  } > "$pins.tmp"
  mv "$pins.tmp" "$pins"
  echo "pinned in $pins"
fi
