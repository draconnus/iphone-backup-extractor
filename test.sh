#!/bin/sh
set -eu
cd "$(dirname "$0")"
runner=$(mktemp -d "${TMPDIR:-/tmp}/photo-tests.XXXXXXXX")
trap 'rm -f "$runner/tests"; rmdir "$runner"' EXIT
xcrun swiftc Backup.swift Diagnostics.swift Hidden.swift Media.swift Staging.swift Ledger.swift Sync.swift SyncTests.swift SyntheticTests.swift -o "$runner/tests"
"$runner/tests" "$runner"
