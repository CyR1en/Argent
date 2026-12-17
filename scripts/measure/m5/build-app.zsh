#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/../../.."

evidence=${1:?usage: build-app.zsh EVIDENCE}
out=$evidence/build
mkdir -p $out

# Xcode's toolchain when xcode-select points at the Command Line Tools, which lack SwiftUI's macros.
if [[ $(xcode-select -p) == */CommandLineTools && -z ${DEVELOPER_DIR:-} ]]; then
  for xcode in /Applications/Xcode*.app(N); do export DEVELOPER_DIR=$xcode/Contents/Developer; break; done
fi

scripts/build-app.sh release

scratch=.build/m5-app
swift build -c release -Xswiftc -DDEBUG --scratch-path $scratch --product Argent
bin=$(swift build -c release -Xswiftc -DDEBUG --scratch-path $scratch --show-bin-path)

app=$out/Argent-m5.app
rm -rf $app
mkdir -p $app/Contents/MacOS $app/Contents/Resources
cp $bin/Argent $app/Contents/MacOS/Argent
scripts/embed-sparkle.sh $app $bin
cp App/Info.plist $app/Contents/Info.plist
plutil -replace CFBundleIdentifier -string camera.argent.Argent.m5 $app/Contents/Info.plist
for bundle in $bin/*.bundle(N); do
  cp -R $bundle $app/Contents/Resources/
done
cp build/Argent.app/Contents/Resources/Assets.car build/Argent.app/Contents/Resources/*.icns(N) $app/Contents/Resources/
cp -R build/Argent.app/Contents/Resources/Stocks $app/Contents/Resources/
scripts/sign-app.sh $app -

xcrun swiftc -O -o $out/argent-drive scripts/measure/develop-memory/drive.swift

{
  print "commit $(git rev-parse HEAD)"
  [[ -z $(git status --porcelain -- Sources Package.swift App) ]] && print "Sources, Package.swift and App as committed" \
    || print "UNCOMMITTED CHANGES in Sources, Package.swift or App"
  print "release -DDEBUG, scratch $scratch"
  print "stocks $(<build/stocks/.stamp)"
  print "$(xcodebuild -version | tr '\n' ' ')"
  print "$(sw_vers -productVersion) ($(sw_vers -buildVersion)), $(sysctl -n hw.model), $(sysctl -n machdep.cpu.brand_string), $(( $(sysctl -n hw.memsize) >> 30 )) GB"
} > $out/built-from.txt
print "built $app and $out/argent-drive"
cat $out/built-from.txt
