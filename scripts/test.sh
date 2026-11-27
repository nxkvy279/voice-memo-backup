#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
arch=$(uname -m)
./scripts/build.sh "$arch"
output="$PWD/.build/$arch"
xcrun --sdk macosx swiftc -swift-version 5 -target "$arch-apple-macosx13.0" -parse-as-library \
    -I "$output" -L "$output" Tests/VoiceMemoBackupCoreTests/*.swift \
    -lVoiceMemoBackupCore -lsqlite3 -o "$output/VoiceMemoBackupTests"
"$output/VoiceMemoBackupTests"
