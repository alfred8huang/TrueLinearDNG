#!/bin/bash
# Compile the package and link a separate public-API client. No signing or run destination.
set -euo pipefail
cd "$(dirname "$0")/.."
scratch="$PWD/.build/verification/ios"
mkdir -p "$scratch"
derived="$scratch/ios-unsigned"
xcodebuild -version
echo "iphoneos SDK $(xcrun --sdk iphoneos --show-sdk-version)"
product="$derived/Build/Products/Release-iphoneos"
out="$scratch/ios.log"
if ! xcodebuild -scheme DNGLinearEngine -configuration Release -destination 'generic/platform=iOS' \
    -derivedDataPath "$derived" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
    ARCHS=arm64 ONLY_ACTIVE_ARCH=NO MTL_FAST_MATH=NO MTL_COMPILER_FLAGS='-fno-fast-math -ffp-contract=off' \
    SWIFT_TREAT_WARNINGS_AS_ERRORS=YES GCC_TREAT_WARNINGS_AS_ERRORS=YES build > "$out" 2>&1; then
    tail -60 "$out"
    exit 1
fi
grep -F '** BUILD SUCCEEDED **' "$out"
if grep -Ei 'warning:|error:|undefined symbols' "$out"; then exit 1; fi
framework="$product/PackageFrameworks/DNGLinearEngine.framework/DNGLinearEngine"
lib="$product/DNGLinearEngine_DNGLinearEngine.bundle/default.metallib"
client="$scratch/PackageClient.dylib"
map="$derived/Build/Intermediates.noindex/GeneratedModuleMaps-iphoneos/CRawNine.modulemap"
xcrun -sdk iphoneos swiftc -sdk "$(xcrun -sdk iphoneos --show-sdk-path)" \
    -target arm64-apple-ios27.0 -module-cache-path "$scratch/consumer-cache" \
    -warnings-as-errors -parse-as-library -emit-library -module-name PackageClient \
    -Xcc "-fmodule-map-file=$map" -I "$product" -F "$product/PackageFrameworks" \
    -framework DNGLinearEngine Verification/PackageClient.swift -o "$client"
for image in "$framework" "$client"; do
    test "$(xcrun lipo -archs "$image")" = arm64
    info=$(xcrun vtool -show-build "$image")
    echo "$info" | grep -E 'platform IOS$'
    echo "$info" | grep -E 'minos 27[.]0$'
    if xcrun otool -l "$image" | grep -F LC_CODE_SIGNATURE; then exit 1; fi
    if xcrun otool -L "$image" | grep -E 'AppKit|Photos.framework|Cocoa.framework'; then exit 1; fi
    echo "$(basename "$image") arm64 iOS linked"
done
xcrun otool -L "$client" | grep -F 'DNGLinearEngine.framework/DNGLinearEngine'
test -s "$lib"
for src in Sources/DNGLinearEngine/Shaders/*.metal; do
    cmp "$src" "$(dirname "$lib")/Shaders/$(basename "$src")"
done
python3 -B - "$lib" <<'PY'
from pathlib import Path
import sys
data = Path(sys.argv[1]).read_bytes()
if b'air.compile.fast_math_enable' in data or data.count(b'air.compile.fast_math_disable') != 10:
    raise SystemExit('Expected a precise Metal library')
for name in (b'reconstruct',b'finish',b'finishDomain',b'finishSRGB',b'seedOptics',b'diffuse',
             b'reduceHalo',b'scatter',b'composeOptics',b'packP3'):
    if name not in data:
        raise SystemExit('Missing kernel '+name.decode())
print('10 Metal kernels, fast math disabled')
PY
echo 'PASS generic iOS arm64 Release, no signing, no compiler warnings, client linked'
