#!/bin/sh
# Checks LocalSyncStore (the database side of iCloud sync) with two scratch databases.
set -e
cd "$(dirname "$0")/.."
out="${TMPDIR:-/tmp}/local-sync-checks"
L=Armstrong-Smart-Hub-App/Core/Local
# Each file is compiled as is; the checks file is the program's entry point (main.swift).
dir=$(mktemp -d)
cp tests/LocalSyncChecks.swift "$dir/main.swift"
xcrun swiftc -O -o "$out" "$L/LocalDB.swift" "$L/LocalSchema.swift" "$L/LocalSyncStore.swift" "$dir/main.swift"
rm -rf "$dir"
"$out"
