#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export LC_ALL=C
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
baseline=scripts/implicit-state-baseline.txt

files=()
while IFS= read -r -d '' file; do
    files+=("$file")
done < <(find NiruxCore/Sources Sources/Nirux -name '*.swift' -type f -print0)

# Each use, as kind, file and line. Ambient inputs count in NiruxCore only,
# concurrency escapes in the app too.
awk '
    function push(kind_, hashes_, multi_) {
        kind[++top] = kind_
        hashes[top] = hashes_
        multi[top] = multi_
        depth[top] = 0
    }
    # A line of Swift with comments and string contents blanked, interpolations kept.
    function strip(rest,    out, token, hash, quote, escape, at, closing) {
        out = ""
        while (rest != "") {
            if (kind[top] == "comment") {
                if (!match(rest, /\/\*|\*\//)) return out
                if (substr(rest, RSTART, 2) == "/*") push("comment")
                else top--
                rest = substr(rest, RSTART + 2)
            } else if (kind[top] == "string") {
                quote = (multi[top] ? "\"\"\"" : "\"") hashes[top]
                escape = "\\" hashes[top]
                at = index(rest, escape)
                closing = index(rest, quote)
                if (!closing && !at) return multi[top] ? out : out "\""
                if (closing && (!at || closing < at)) {
                    top--
                    out = out "\""
                    rest = substr(rest, closing + length(quote))
                } else if (substr(rest, at + length(escape), 1) == "(") {
                    push("code")
                    out = out " "
                    rest = substr(rest, at + length(escape) + 1)
                } else rest = substr(rest, at + length(escape) + 1)
            } else {
                if (!match(rest, /\/\/|\/\*|#*"|[()]/)) return out rest
                out = out substr(rest, 1, RSTART - 1)
                token = substr(rest, RSTART, RLENGTH)
                rest = substr(rest, RSTART + RLENGTH)
                if (token == "//") return out
                if (token == "/*") {
                    push("comment")
                    out = out " "
                } else if (token == ")" && top && !depth[top]) {
                    top--
                    out = out " "
                } else if (token == "(" || token == ")") {
                    depth[top] += token == "(" ? 1 : -1
                    out = out token
                } else {
                    hash = substr(token, 1, length(token) - 1)
                    # A quote with none after it on its line opens no string: /"/ is a regex.
                    if (substr(rest, 1, 2) == "\"\"" || index(rest, "\"" hash)) {
                        push("string", hash, substr(rest, 1, 2) == "\"\"")
                        out = out "\""
                    }
                }
            }
        }
        return out
    }
    # Each use of a kind in the code, by line: a chain may wrap lines.
    function find(kind_, pattern,    rest, line, before, use, counted) {
        rest = code
        line = 0
        while (match(rest, "[^[:alnum:]_]" pattern)) {
            before = substr(rest, 1, RSTART)
            use = substr(rest, RSTART + 1, RLENGTH - 1)
            rest = substr(rest, RSTART + RLENGTH)
            counted = !(use ~ /[[:alnum:]_]$/ && rest ~ /^[[:alnum:]_]/) && !declares(kind_, before)
            line += gsub(/\n/, "", before)
            if (counted) print kind_, file, line
            line += gsub(/\n/, "", use)
        }
    }
    # Task declared, extended or written as a type starts no task.
    function declares(kind_, before) {
        return kind_ == "Task" && before ~ /([^[:alnum:]_](extension|struct|class|enum|actor|protocol|as[?!]?|is)[[:space:]]*|(->|:)[ \t]*)$/
    }
    function flush(    i) {
        if (file == "") return
        if (file ~ /^NiruxCore\//) {
            for (i = 1; i <= members; i++) {
                split(member[i], parts, ".")
                find(member[i], parts[1] type "(=[[:space:]]*)?\\.[[:space:]]*" parts[2])
            }
            for (i = 1; i <= calls; i++) find(call[i] "()", call[i] type init "\\([[:space:]]*\\)")
            find("Date(timeIntervalSinceNow:)", "Date" type init "\\([[:space:]]*timeIntervalSinceNow[[:space:]]*:")
            find("Task", "Task" type init "(\\{|\\([[:space:]]*(priority|name|operation|executorPreference)[[:space:]]*:)")
        }
        find("@unchecked", "@unchecked")
        find("nonisolated(unsafe)", "nonisolated[[:space:]]*\\([[:space:]]*unsafe[[:space:]]*\\)")
    }
    BEGIN {
        members = split("FileManager.default URLSession.shared ProcessInfo.processInfo UserDefaults.standard NotificationCenter.default Date.now Task.detached", member)
        calls = split("Date UUID NSHomeDirectory", call)
        # Generic arguments, then .init or = .init after a type.
        type = "[[:space:]]*(<([^<>]|<[^<>]*>)*>)?[[:space:]]*"
        init = "((=[[:space:]]*)?\\.[[:space:]]*init[[:space:]]*)?"
    }
    FNR == 1 {
        flush()
        file = FILENAME
        code = "\n"
        top = 0
        kind[0] = "code"
        depth[0] = 0
    }
    {
        code = code strip($0) "\n"
        if (kind[top] == "string" && !multi[top]) top--
    }
    END { flush() }
' "${files[@]}" > "$scratch/uses"
awk '{ count[$1 " " $2]++ } END { for (key in count) print key, count[key] }' "$scratch/uses" | sort > "$scratch/observed"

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
        [[ $change == rose ]] || continue
        echo "$file has $now $kind, $was in the baseline:" >&2
        awk -v kind="$kind" -v file="$file" '
            FILENAME == ARGV[1] { if ($1 == kind && $2 == file) lines[$3]; next }
            FNR in lines { print "    " FILENAME ":" FNR ":" $0 }
        ' "$scratch/uses" "$file" >&2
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
echo "Checked ${#files[@]} files: no implicit state beyond the $(awk '{ n += $3 } END { print n + 0 }' "$baseline") in $baseline."
