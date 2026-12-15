#!/bin/bash
# Runs some of the app's test classes on this Mac with Xcode's toolchain: the
# Command Line Tools have no XCTest. Xcode's Swift differs from the Tools',
# so it builds in a folder of its own instead of rebuilding .build/debug.
# The whole suite stays CI's: some classes open windows or the Keychain, so
# an empty filter (an unset variable) is refused.
# Usage: scripts/test-app.sh 'ClassA|ClassB/testName' [swift test arguments]
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ $# -lt 1 || $1 == -* || -z ${1//[[:space:]]/} ]]; then
    echo "usage: $0 <test filter> [swift test arguments]" >&2
    exit 2
fi
filter=$1
shift
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
if ! DEVELOPER_DIR=$DEVELOPER_DIR xcrun --find xctest > /dev/null 2>&1; then
    echo "No XCTest under $DEVELOPER_DIR: install Xcode or set DEVELOPER_DIR, else leave the tests to CI." >&2
    exit 2
fi
exec swift test --scratch-path .build/xcode --filter "$filter" "$@"
