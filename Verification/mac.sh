#!/bin/bash
# Exercise the SwiftPM resource fallback and Xcode's precise Metal library.
set -euo pipefail
cd "$(dirname "$0")/.."
scratch="$PWD/.build/verification/mac"
mkdir -p "$scratch"

swift test -c release -Xswiftc -warnings-as-errors --scratch-path "$scratch/swift" \
    2>&1 | tee "$scratch/swift.log"
xcodebuild -scheme DNGLinearEngine -configuration Release \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "$scratch/xcode" \
    CODE_SIGNING_ALLOWED=NO ENABLE_TESTABILITY=YES MTL_FAST_MATH=NO \
    MTL_COMPILER_FLAGS='-fno-fast-math -ffp-contract=off' \
    SWIFT_TREAT_WARNINGS_AS_ERRORS=YES GCC_TREAT_WARNINGS_AS_ERRORS=YES \
    -parallel-testing-enabled NO test 2>&1 | tee "$scratch/xcode.log"
for log in "$scratch/swift.log" "$scratch/xcode.log"; do
    grep -Eq 'Executed [1-9][0-9]* tests, with 0 failures' "$log"
    if grep -Eq '[1-9][0-9]* tests? skipped|[1-9][0-9]* tests?, with [1-9][0-9]* tests? skipped|Test Case .* skipped' "$log"; then
        exit 1
    fi
done
echo 'PASS macOS Release tests in SwiftPM and Xcode'
