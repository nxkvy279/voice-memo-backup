#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
arch="${1:-$(uname -m)}"
if [[ "$arch" != arm64 && "$arch" != x86_64 ]]; then
    echo "Use arm64 or x86_64." >&2
    exit 2
fi
output="$PWD/.build/$arch"
mkdir -p "$output"
common=(-swift-version 5 -target "$arch-apple-macosx13.0" -parse-as-library -O)
xcrun --sdk macosx swiftc "${common[@]}" -emit-library -static -emit-module -enable-testing \
    -module-name VoiceMemoBackupCore -emit-module-path "$output/VoiceMemoBackupCore.swiftmodule" \
    Sources/VoiceMemoBackupCore/*.swift -o "$output/libVoiceMemoBackupCore.a"
xcrun --sdk macosx swiftc "${common[@]}" -I "$output" -L "$output" \
    Sources/VoiceMemoBackup/Main.swift -lVoiceMemoBackupCore -lsqlite3 -o "$output/VoiceMemoBackup"
printf '%s\n' "$output/VoiceMemoBackup"
