#!/bin/bash
# Checks the TLA+ models in Specs/<Module>/: <Module>_Fixed.cfg must pass,
# each <Module>_Buggy*.cfg must violate the invariant its "Expect:" line
# names. TLC needs Java 11+ (JAVA, else java on the PATH).
# --sync <base>: fails when a file a spec's "Models:" line names changed
# since <base> and the spec's folder didn't, unless each commit that changed
# it, merges included, has a "Model-unchanged: <reason>" trailer.
set -euo pipefail
cache=${NIRUX_TLA_CACHE:-$HOME/Library/Caches/nirux-tla}
[[ $cache == /* ]] || cache=$PWD/$cache
java=${JAVA:-java}
[[ $java != */* || $java == /* ]] || java=$PWD/$java
cd "$(dirname "$0")/.."

if [[ ${1:-} == --sync ]]; then
    base=${2:?usage: $0 --sync <base>}
    git merge-base "$base" HEAD >/dev/null || { echo "$base and HEAD share no history." >&2; exit 2; }
    status=0
    for folder in Specs/*; do
        [[ -d $folder ]] || continue
        spec=$folder/${folder#Specs/}.tla
        [[ -f $spec ]] || { echo "$folder has no ${spec##*/}." >&2; status=1; continue; }
        list=$(sed -n 's/^\\\* Models: //p' "$spec" | tr '\n' ',')
        [[ -n $list ]] || { echo "$spec has no Models: line." >&2; status=1; continue; }
        IFS=', ' read -ra models <<<"$list"
        for model in "${models[@]}"; do
            if [[ ! -e $model ]]; then
                echo "$spec models $model, which doesn't exist." >&2
                status=1
            elif ! git diff --quiet "$base"...HEAD -- "$model" && git diff --quiet "$base"...HEAD -- "$folder"; then
                commits=$(git log --format='%h %(trailers:key=Model-unchanged,valueonly,separator=%x20)' \
                    "$base"..HEAD -- "$model")
                if [[ -z $commits ]] || grep -qE '^[0-9a-f]+ *$' <<<"$commits"; then
                    echo "$model changed but $spec didn't: update it, or add a 'Model-unchanged: <reason>' trailer to each commit that changed it." >&2
                    status=1
                fi
            fi
        done
    done
    exit $status
fi

version=1.7.4
sha256=936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88
jar=$cache/tla2tools-$version.jar

"$java" -version >/dev/null 2>&1 || { echo "No Java: set JAVA to a Java 11+ binary." >&2; exit 2; }
if ! shasum -a 256 -c --status <<<"$sha256  $jar" 2>/dev/null; then
    mkdir -p "$cache"
    curl -fsSL -o "$jar.part" "https://github.com/tlaplus/tlaplus/releases/download/v$version/tla2tools.jar"
    shasum -a 256 -c --status <<<"$sha256  $jar.part" || { echo "tla2tools.jar doesn't match its checksum." >&2; exit 1; }
    mv "$jar.part" "$jar"
fi

meta=$(mktemp -d)
trap 'rm -rf "$meta"' EXIT
status=0
for cfg in Specs/*/*.cfg; do
    folder=$(dirname "$cfg")
    name=$(basename "$cfg" .cfg)
    module=${name%%_*}
    output=$(cd "$folder" && "$java" -XX:+UseParallelGC -cp "$jar" tlc2.TLC -workers auto \
        -metadir "$meta/$name" -config "$name.cfg" "$module.tla" 2>&1) && code=0 || code=$?
    case $name in
        *_Fixed)
            [[ $code == 0 ]] && verdict=passed || verdict="FAILED (exit $code)" ;;
        *_Buggy*)
            expect=$(sed -n 's/^\\\* Expect: //p' "$cfg")
            if [[ -n $expect ]] && grep -q "^Error: Invariant $expect is violated" <<<"$output"; then
                verdict="violates $expect, as expected"
            else
                verdict="FAILED: should violate ${expect:-the invariant an Expect: line names} (exit $code)"
            fi ;;
        *)
            verdict="FAILED: a config name ends in _Fixed or _Buggy<Case>" ;;
    esac
    echo "$cfg: $verdict"
    if [[ $verdict == FAILED* ]]; then
        grep '^Error:' <<<"$output" >&2 || true
        tail -30 <<<"$output" >&2
        status=1
    fi
done
exit $status
