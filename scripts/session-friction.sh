#!/bin/bash
# session-friction.sh [yyyy-mm-dd] [space folder]
#
# Prints what slowed the agent sessions of a space down on a day (yesterday
# when not given), from their transcripts. It writes nothing and calls no
# model. In a Nirux terminal, the space is the terminal's.
set -euo pipefail
cd "$(dirname "$0")/.."

day="${1:-$(date -v-1d +%Y-%m-%d)}"
space="${2:-$(dirname "${NIRUX_PROJECT_BRIEF:?Give the space folder: the one that holds sessions.jsonl.}")}"
sleeps=$(mktemp)
trap 'rm -f "$sleeps"' EXIT
pmset -g log | awk '/^[0-9]+-/ && (!found++ || $4 == "Sleep")' > "$sleeps"

swift build --package-path NiruxCore --product nirux-friction >&2
"$(swift build --package-path NiruxCore --show-bin-path)/nirux-friction" "$day" "$space" "${CODEX_HOME:-$HOME/.codex}/sessions" "$sleeps" "$(date +%s)"
