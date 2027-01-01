#!/bin/sh
set -eu
cd "$(dirname "$0")"
app="build/iPhone Backup Extractor.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Info.plist "$app/Contents/"
icons="build/Archive.iconset"
mkdir -p "$icons"
for size in 16 32 128 256 512; do
    sips -s format png -z "$size" "$size" Archive.svg --out "$icons/icon_${size}x${size}.png" >/dev/null
    retina=$((size * 2))
    sips -s format png -z "$retina" "$retina" Archive.svg --out "$icons/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$icons" -o "$app/Contents/Resources/Archive.icns"
xcrun swiftc -target "$(uname -m)-apple-macos14.0" -O Backup.swift Diagnostics.swift Hidden.swift Media.swift Staging.swift Ledger.swift Sync.swift SystemPhotos.swift SyncView.swift App.swift -o "$app/Contents/MacOS/Extractor"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
