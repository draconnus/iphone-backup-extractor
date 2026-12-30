#!/bin/sh
set -eu
cd "$(dirname "$0")"
app="build/iPhone Photo Extractor.app"
mkdir -p "$app/Contents/MacOS"
cp Info.plist "$app/Contents/"
xcrun swiftc -target "$(uname -m)-apple-macos14.0" -O Backup.swift Media.swift Staging.swift Ledger.swift Sync.swift SystemPhotos.swift SyncView.swift App.swift -o "$app/Contents/MacOS/Extractor"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
