#!/bin/bash
# swift build, printing only its errors, each once, then its verdict, and
# exiting with swift's status: its log runs to thousands of colored lines.
# Usage: scripts/build-errors.sh [swift build arguments], e.g. -c release
set -uo pipefail
cd "$(dirname "$0")/.."

shown=${NIRUX_BUILD_ERRORS:-30}
log=$(mktemp)
trap 'rm -f "$log"' EXIT
swift build "$@" > "$log" 2>&1
status=$?

# The errors at a file and line; swift's own when none points at one (a
# manifest, a missing module).
clean=$(sed $'s/\x1b\\[[0-9;]*m//g' "$log")
errors=$(awk '/^[^[:space:]].*:[0-9]+(:[0-9]+)?: (fatal )?error:/ && !seen[$0]++' <<< "$clean")
[[ -n $errors ]] || errors=$(awk '/^(fatal )?error:/ && !seen[$0]++' <<< "$clean")
if [[ -n $errors ]]; then
    printf '%s\n' "$errors" | head -n "$shown"
    count=$(printf '%s\n' "$errors" | wc -l | tr -d ' ')
    if (( count > shown )); then echo "… and $((count - shown)) more errors"; fi
fi

if (( status == 0 )); then
    grep -a 'Build complete' "$log" | tail -n 1
else
    echo "swift build failed (exit $status)"
fi
exit "$status"
