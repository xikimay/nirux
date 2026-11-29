#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export LC_ALL=C
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
baseline=scripts/implicit-state-baseline.txt

# Count in Swift's parse, so comments and strings never count. The parse
# keeps no #if block, active or not: code inside one goes uncounted.
dumps=()
while IFS= read -r -d '' file; do
    dumps+=(-primary-file "$file" -o "$scratch/${#dumps[@]}.ast")
done < <(find NiruxCore/Sources Sources/Nirux -name '*.swift' -type f -print0)
swiftc -frontend -dump-parse -swift-version 6 "${dumps[@]}" 2> "$scratch/diagnostics" || {
    cat "$scratch/diagnostics" >&2
    exit 1
}

awk '
    function attr(key) {
        if (!match($0, " " key "=\"[^\"]*\"")) return ""
        return substr($0, RSTART + length(key) + 3, RLENGTH - length(key) - 4)
    }
    # Ambient inputs count in NiruxCore only, concurrency escapes everywhere.
    function count(kind) {
        if (file ~ /^NiruxCore\// || kind == "@unchecked" || kind == "nonisolated(unsafe)") found[kind " " file]++
    }
    BEGIN {
        split("FileManager.default URLSession.shared ProcessInfo.processInfo UserDefaults.standard NotificationCenter.default Date.now Task.detached", list)
        for (i in list) member[list[i]]
        split("Date UUID NSHomeDirectory", list)
        for (i in list) nullary[list[i]]
    }
    FNR == 1 {
        file = $0
        sub(/^\(source_file "/, "", file)
        sub(/"\)*$/, "", file)
        skip = -1
        want = ""
    }
    {
        match($0, /^ */)
        if (skip >= 0 && RLENGTH > skip) next
        skip = -1
        # processed_init repeats original_init, and an enum repeats its cases as members.
        if (/^ *\((processed_init=|enum_case_decl )/) {
            skip = RLENGTH
            next
        }
        node = $0
        sub(/^ *\(([a-z_]+=)?/, "", node)
        sub(/[ )].*/, "", node)
        # Task<Void, Never> is Task to the rule.
        if (node == "unresolved_specialize_expr") next
        name = node == "unresolved_decl_ref_expr" ? attr("name") : node == "unresolved_dot_expr" ? attr("field") : ""

        # A member or a call comes before its base or callee.
        if (want == "base" && (name "." field) in member) count(name "." field)
        if (want == "callee" && node == "unresolved_decl_ref_expr") {
            if (name == "Task") count(name)
            else if (name in nullary) {
                want = "no arguments"
                called = name
                next
            }
        }
        if (want == "no arguments" && /^ *\(argument_list\)/) count(called "()")
        want = ""
        if (node == "call_expr") want = "callee"
        if (node == "unresolved_dot_expr") {
            want = "base"
            field = name
        }
        if (node == "nonisolated_attr" && / unsafe([ )]|$)/) count("nonisolated(unsafe)")
        if (node ~ /_decl$/) for (k = gsub(/@unchecked/, "&"); k > 0; k--) count("@unchecked")
    }
    END { for (key in found) print key, found[key] }
' "$scratch"/*.ast | sort > "$scratch/observed"

if ! diff -u "$baseline" "$scratch/observed" >&2; then
    awk '
        FILENAME == ARGV[1] { was[$1 " " $2] = $3; next }
        { now[$1 " " $2] = $3 }
        END {
            for (key in now) if (now[key] + 0 > was[key] + 0) print "rose", key, now[key], was[key] + 0
            for (key in was) if (was[key] + 0 > now[key] + 0) print "fell", key
        }
    ' "$baseline" "$scratch/observed" | sort > "$scratch/changes"
    while read -r change kind file now was; do
        if [[ $change == rose ]]; then
            echo "$file has $now $kind, $was in the baseline:" >&2
            grep -HnwF -- "$kind" "$file" | sed 's/^/    /' >&2 || true
        fi
    done < "$scratch/changes"
    if grep -q '^rose' "$scratch/changes"; then
        echo "Remove the new ones, or raise their counts in $baseline in this pull request with one line in its description saying why." >&2
    fi
    if grep -q '^fell' "$scratch/changes"; then
        echo "Lower the counts that fell in $baseline, deleting a line at 0, to keep the gain." >&2
    fi
    if [[ ! -s $scratch/changes ]]; then
        echo "Write $baseline as the + lines above." >&2
    fi
    exit 1
fi
echo "Checked $(( ${#dumps[@]} / 4 )) files: no implicit state beyond the $(awk '{ n += $3 } END { print n + 0 }' "$baseline") in $baseline."
